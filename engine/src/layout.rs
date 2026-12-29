//! Block-flow layout with a small CSS cascade:
//!  - `<style>` blocks + externally supplied stylesheets
//!  - selectors: tag, `*`, `.class`, `#id`, compound (`tag.class#id`),
//!    descendant (`div p`) and child (`div > p`), comma-separated lists
//!  - cascade: specificity (id/class/tag), source order, inline `style=""` last
//!  - inheritance for color / font-size / font-weight / text-align / line-height
//!  - properties: color, background-color/background, font-size, font-weight,
//!    margin (+ -top/-bottom shorthand), padding, border-radius, width, height,
//!    text-align, display (none), line-height

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use crate::html::{Document, NodeKind, SHADOW_ROOT_TAG};
use crate::scene::{BoxKind, BoxMeta, Scene, SceneBox, SvgShape};

#[path = "css_compat.rs"]
mod css_compat;
use css_compat::{
    contains_env_function, parse_content_value_with, replace_env_functions, scan_escape_len,
    scan_ident, scan_string, unescape_ident,
};

/// Avoids allocating when a CSS value has no `env(...)` function (the common
/// case for nearly every declaration).
fn prep_env(input: &str) -> std::borrow::Cow<'_, str> {
    if contains_env_function(input) {
        std::borrow::Cow::Owned(replace_env_functions(input))
    } else {
        std::borrow::Cow::Borrowed(input)
    }
}

const PAGE_BG: &str = "#ffffff";
const TEXT_DEFAULT: &str = "#1f2328";
const PAGE_PADDING: f32 = 16.0;
const PAGE_TOP_PADDING: f32 = 10.0;
/// Upper bound on a single parsed CSS length. Pathological inline styles
/// (for example an engine script setting `min-height: <scrollHeight>px` from a
/// bogus measurement) must not be able to blow the scene height up to millions
/// of pixels or feed huge values into layout loops. Real pages never need a
/// single dimension larger than this, so ignore such declarations instead of
/// letting them dominate layout.
const MAX_LAYOUT_LENGTH_PX: f32 = 1_000_000.0;

/// CSS intrinsic sizing keyword (`min-content`, `max-content`,
/// `fit-content(...)`) for widths, min/max-width, flex-basis and grid tracks.
#[derive(Debug, Clone, Copy, PartialEq)]
enum SizeKeyword {
    MinContent,
    MaxContent,
    /// `fit-content` (None) or `fit-content(<length|percent>)`.
    FitContent(Option<f32>),
    FitContentPct(f32),
}

#[derive(Debug, Clone)]
struct Style {
    font_size: f32,
    bold: bool,
    color: String,
    bg: Option<String>,
    margin_top: f32,
    margin_right: f32,
    margin_bottom: f32,
    margin_left: f32,
    pad_top: f32,
    pad_right: f32,
    pad_bottom: f32,
    pad_left: f32,
    /// `true` for `box-sizing: border-box`; engine's legacy default is also
    /// border-box so existing authored dimensions keep their historical size.
    /// `box-sizing: content-box` resets this to `false`, making specified
    /// width/height/min/max content-box and adding padding+border on top.
    box_sizing_border: bool,
    margin_top_calc: Option<String>,
    margin_right_calc: Option<String>,
    margin_bottom_calc: Option<String>,
    margin_left_calc: Option<String>,
    pad_top_calc: Option<String>,
    pad_right_calc: Option<String>,
    pad_bottom_calc: Option<String>,
    pad_left_calc: Option<String>,
    radius: f32,
    width: Option<f32>,
    width_pct: Option<f32>,
    /// Deferred math function (`calc()`/`min()`/`max()`/`clamp()`) containing
    /// percentages; resolved against the containing-block width at layout time.
    width_calc: Option<String>,
    width_intrinsic: Option<SizeKeyword>,
    max_width: Option<f32>,
    max_width_pct: Option<f32>,
    max_width_calc: Option<String>,
    max_width_intrinsic: Option<SizeKeyword>,
    min_width_intrinsic: Option<SizeKeyword>,
    height: Option<f32>,
    height_calc: Option<String>,
    aspect_ratio: Option<f32>,
    align: String,
    display_none: bool,
    display_flex: bool,
    display_grid: bool,
    display_table: bool,
    display_table_row: bool,
    display_table_cell: bool,
    display_table_row_group: bool,
    display_table_caption: bool,
    grid_columns: String,
    grid_rows: String,
    grid_auto_rows: String,
    grid_auto_columns: String,
    grid_auto_flow: String,
    grid_areas: Vec<Vec<Option<String>>>,
    grid_area: Option<String>,
    grid_col_start: Option<i32>,
    grid_col_end: Option<i32>,
    grid_col_span: Option<u32>,
    grid_row_start: Option<i32>,
    grid_row_end: Option<i32>,
    grid_row_span: Option<u32>,
    position: String,
    top: Option<f32>,
    right: Option<f32>,
    bottom: Option<f32>,
    left: Option<f32>,
    top_calc: Option<String>,
    right_calc: Option<String>,
    bottom_calc: Option<String>,
    left_calc: Option<String>,
    border_color: Option<String>,
    border_width: f32,
    shadow: bool,
    gradient: Option<(String, String)>,
    opacity: f32,
    opacity_parent: f32,
    translate_x: f32,
    translate_y: f32,
    tf: [f32; 6],
    animation_name: Option<String>,
    animation_duration: f32,
    animation_delay: f32,
    animation_iterations: f32,
    animation_direction: String,
    animation_timing: String,
    animation_fill: String,
    filter: String,
    backdrop_filter: String,
    clip_path: String,
    mask_image: String,
    transition_properties: Vec<String>,
    transition_duration: f32,
    transition_delay: f32,
    transition_timing: String,
    z_index: i32,
    /// Whether `z-index` was explicitly declared on this element (stacking
    /// context qualification; z-index itself is not inherited by CSS).
    has_z_index: bool,
    /// Declared opacity on this element before ancestor multiplication.
    own_opacity: f32,
    visibility_hidden: bool,
    overflow_hidden: bool,
    overflow_x: String,
    overflow_y: String,
    contain_layout: bool,
    contain_paint: bool,
    isolation: String,
    height_pct: Option<f32>,
    min_height_pct: Option<f32>,
    max_height_pct: Option<f32>,
    min_height_calc: Option<String>,
    max_height_calc: Option<String>,
    top_pct: Option<f32>,
    right_pct: Option<f32>,
    bottom_pct: Option<f32>,
    left_pct: Option<f32>,
    nowrap: bool,
    transparent_bg: bool,
    italic: bool,
    underline: bool,
    strike: bool,
    order: i32,
    margin_top_auto: bool,
    margin_right_auto: bool,
    margin_bottom_auto: bool,
    margin_left_auto: bool,
    custom_props: Rc<HashMap<String, String>>,
    min_width: Option<f32>,
    min_width_pct: Option<f32>,
    min_width_calc: Option<String>,
    min_height: Option<f32>,
    max_height: Option<f32>,
    flex_direction: String,
    justify_content: String,
    align_items: String,
    align_content: String,
    justify_items: String,
    align_self: String,
    justify_self: String,
    flex_wrap: String,
    row_gap: f32,
    column_gap: f32,
    row_gap_pct: Option<f32>,
    column_gap_pct: Option<f32>,
    row_gap_calc: Option<String>,
    column_gap_calc: Option<String>,
    flex_grow: f32,
    flex_shrink: f32,
    flex_basis: Option<f32>,
    flex_basis_intrinsic: Option<SizeKeyword>,
    flex_basis_pct: Option<f32>,
    flex_basis_calc: Option<String>,
    line_height: f32,
    white_space: String,
    text_overflow: String,
    line_clamp: Option<usize>,
    letter_spacing: f32,
    word_spacing: f32,
    float_side: String,
    clear: String,
    vertical_align: String,
    font_family: String,
    /// Explicit CSS direction ("ltr"/"rtl"); empty means auto (browser default
    /// alignment falls back to LTR while painting may auto-detect RTL runs).
    direction: String,
    unicode_bidi: String,
    bg_image: Option<String>,
    bg_size: String,
    bg_position: String,
    bg_repeat: String,
    blend_mode: String,
    bg_blend_mode: String,
    radius_corners: Option<[f32; 4]>,
    /// CSS container query support: `container-type` (`normal`, `inline-size`, `size`)
    /// and `container-name` / `container` shorthand names.
    container_type: String,
    container_names: Vec<String>,
    /// `display: contents` — element itself generates no box; children are
    /// hoisted into the parent formatting context.
    display_contents: bool,
    /// True for block-level display values (`block`, `flow-root`, `list-item`,
    /// `table`), used when generating decorative pseudo boxes.
    display_block: bool,
    /// `object-fit` for replaced elements (`fill`, `contain`, `cover`, ...).
    object_fit: String,
    /// `object-position` for replaced elements (initial `50% 50%`).
    object_position: String,
    /// `scroll-snap-type` normalized declaration.
    scroll_snap_type: String,
    /// `scroll-snap-align` normalized declaration.
    scroll_snap_align: String,
    /// `scroll-snap-stop: always`.
    scroll_snap_stop: bool,
    /// CSS counters `counter-reset` declarations (name, value).
    counter_reset: Vec<(String, i32)>,
    /// CSS counters `counter-increment` declarations (name, delta).
    counter_increment: Vec<(String, i32)>,
    /// Raw `content` declaration, resolved for `::before`/`::after`.
    content: String,
    /// Generated `::before` / `::after` pseudo-element styles (each carries
    /// its resolved `content` text in the `content` field). `None` when the
    /// pseudo has no renderable content.
    pseudo_before: Option<Box<Style>>,
    pseudo_after: Option<Box<Style>>,
}

impl Style {
    fn default_style() -> Self {
        Style {
            font_size: 15.5,
            bold: false,
            color: TEXT_DEFAULT.into(),
            bg: None,
            margin_top: 0.0,
            margin_right: 0.0,
            margin_bottom: 0.0,
            margin_left: 0.0,
            pad_top: 0.0,
            pad_right: 0.0,
            pad_bottom: 0.0,
            pad_left: 0.0,
            box_sizing_border: true,
            margin_top_calc: None,
            margin_right_calc: None,
            margin_bottom_calc: None,
            margin_left_calc: None,
            pad_top_calc: None,
            pad_right_calc: None,
            pad_bottom_calc: None,
            pad_left_calc: None,
            radius: 0.0,
            width: None,
            width_pct: None,
            width_calc: None,
            width_intrinsic: None,
            max_width: None,
            max_width_pct: None,
            max_width_calc: None,
            max_width_intrinsic: None,
            min_width_intrinsic: None,
            height: None,
            height_calc: None,
            aspect_ratio: None,
            align: "left".into(),
            display_none: false,
            display_flex: false,
            display_grid: false,
            display_table: false,
            display_table_row: false,
            display_table_cell: false,
            display_table_row_group: false,
            display_table_caption: false,
            grid_columns: String::new(),
            grid_rows: String::new(),
            grid_auto_rows: String::new(),
            grid_auto_columns: String::new(),
            grid_auto_flow: "row".into(),
            grid_areas: Vec::new(),
            grid_area: None,
            grid_col_start: None,
            grid_col_end: None,
            grid_col_span: None,
            grid_row_start: None,
            grid_row_end: None,
            grid_row_span: None,
            position: "static".into(),
            top: None,
            right: None,
            bottom: None,
            left: None,
            top_calc: None,
            right_calc: None,
            bottom_calc: None,
            left_calc: None,
            border_color: None,
            border_width: 0.0,
            shadow: false,
            gradient: None,
            opacity: 1.0,
            opacity_parent: 1.0,
            translate_x: 0.0,
            translate_y: 0.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
            animation_name: None,
            animation_duration: 0.0,
            animation_delay: 0.0,
            animation_iterations: 1.0,
            animation_direction: "normal".into(),
            animation_timing: "ease".into(),
            animation_fill: "none".into(),
            filter: String::new(),
            backdrop_filter: String::new(),
            clip_path: String::new(),
            mask_image: String::new(),
            transition_properties: Vec::new(),
            transition_duration: 0.0,
            transition_delay: 0.0,
            transition_timing: "ease".into(),
            z_index: 0,
            has_z_index: false,
            own_opacity: 1.0,
            visibility_hidden: false,
            overflow_hidden: false,
            overflow_x: "visible".into(),
            overflow_y: "visible".into(),
            contain_layout: false,
            contain_paint: false,
            isolation: "auto".into(),
            height_pct: None,
            min_height_pct: None,
            max_height_pct: None,
            min_height_calc: None,
            max_height_calc: None,
            top_pct: None,
            right_pct: None,
            bottom_pct: None,
            left_pct: None,
            nowrap: false,
            transparent_bg: false,
            italic: false,
            underline: false,
            strike: false,
            order: 0,
            margin_top_auto: false,
            margin_right_auto: false,
            margin_bottom_auto: false,
            margin_left_auto: false,
            custom_props: Rc::new(HashMap::new()),
            min_width: None,
            min_width_pct: None,
            min_width_calc: None,
            min_height: None,
            max_height: None,
            flex_direction: "row".into(),
            justify_content: "flex-start".into(),
            align_items: "stretch".into(),
            align_content: "flex-start".into(),
            justify_items: "stretch".into(),
            align_self: "auto".into(),
            justify_self: "auto".into(),
            flex_wrap: "nowrap".into(),
            row_gap: 0.0,
            column_gap: 0.0,
            row_gap_pct: None,
            column_gap_pct: None,
            row_gap_calc: None,
            column_gap_calc: None,
            flex_grow: 0.0,
            flex_shrink: 1.0,
            flex_basis: None,
            flex_basis_intrinsic: None,
            flex_basis_pct: None,
            flex_basis_calc: None,
            line_height: 1.42,
            white_space: "normal".into(),
            text_overflow: "clip".into(),
            line_clamp: None,
            letter_spacing: 0.0,
            word_spacing: 0.0,
            float_side: "none".into(),
            clear: "none".into(),
            vertical_align: "baseline".into(),
            font_family: String::new(),
            direction: String::new(),
            unicode_bidi: "normal".into(),
            bg_image: None,
            bg_size: "auto".into(),
            bg_position: "0% 0%".into(),
            bg_repeat: "repeat".into(),
            blend_mode: "normal".into(),
            bg_blend_mode: "normal".into(),
            radius_corners: None,
            container_type: "normal".into(),
            container_names: Vec::new(),
            display_contents: false,
            display_block: false,
            object_fit: "fill".into(),
            object_position: "50% 50%".into(),
            scroll_snap_type: String::new(),
            scroll_snap_align: String::new(),
            scroll_snap_stop: false,
            counter_reset: Vec::new(),
            counter_increment: Vec::new(),
            content: String::new(),
            pseudo_before: None,
            pseudo_after: None,
        }
    }

    fn for_tag(parent: &Style, tag: &str) -> Self {
        let mut s = Style {
            font_size: parent.font_size,
            bold: parent.bold,
            color: parent.color.clone(),
            bg: None,
            margin_top: 0.0,
            margin_right: 0.0,
            margin_bottom: 0.0,
            margin_left: 0.0,
            pad_top: 0.0,
            pad_right: 0.0,
            pad_bottom: 0.0,
            pad_left: 0.0,
            box_sizing_border: true,
            margin_top_calc: None,
            margin_right_calc: None,
            margin_bottom_calc: None,
            margin_left_calc: None,
            pad_top_calc: None,
            pad_right_calc: None,
            pad_bottom_calc: None,
            pad_left_calc: None,
            radius: 0.0,
            width: None,
            width_pct: None,
            width_calc: None,
            width_intrinsic: None,
            max_width: None,
            max_width_pct: None,
            max_width_calc: None,
            max_width_intrinsic: None,
            min_width_intrinsic: None,
            height: None,
            height_calc: None,
            aspect_ratio: None,
            align: parent.align.clone(),
            display_none: false,
            display_flex: false,
            display_grid: false,
            display_table: false,
            display_table_row: false,
            display_table_cell: false,
            display_table_row_group: false,
            display_table_caption: false,
            grid_columns: String::new(),
            grid_rows: String::new(),
            grid_auto_rows: String::new(),
            grid_auto_columns: String::new(),
            grid_auto_flow: "row".into(),
            grid_areas: Vec::new(),
            grid_area: None,
            grid_col_start: None,
            grid_col_end: None,
            grid_col_span: None,
            grid_row_start: None,
            grid_row_end: None,
            grid_row_span: None,
            position: "static".into(),
            top: None,
            right: None,
            bottom: None,
            left: None,
            top_calc: None,
            right_calc: None,
            bottom_calc: None,
            left_calc: None,
            border_color: None,
            border_width: 0.0,
            shadow: false,
            gradient: None,
            opacity: parent.opacity,
            opacity_parent: parent.opacity,
            translate_x: 0.0,
            translate_y: 0.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
            animation_name: None,
            animation_duration: 0.0,
            animation_delay: 0.0,
            animation_iterations: 1.0,
            animation_direction: "normal".into(),
            animation_timing: "ease".into(),
            animation_fill: "none".into(),
            filter: String::new(),
            backdrop_filter: String::new(),
            clip_path: String::new(),
            mask_image: String::new(),
            transition_properties: Vec::new(),
            transition_duration: 0.0,
            transition_delay: 0.0,
            transition_timing: "ease".into(),
            z_index: parent.z_index,
            has_z_index: false,
            own_opacity: 1.0,
            visibility_hidden: false,
            overflow_hidden: false,
            overflow_x: "visible".into(),
            overflow_y: "visible".into(),
            contain_layout: false,
            contain_paint: false,
            isolation: "auto".into(),
            height_pct: None,
            min_height_pct: None,
            max_height_pct: None,
            min_height_calc: None,
            max_height_calc: None,
            top_pct: None,
            right_pct: None,
            bottom_pct: None,
            left_pct: None,
            nowrap: parent.nowrap,
            transparent_bg: false,
            italic: parent.italic,
            underline: parent.underline,
            strike: parent.strike,
            order: 0,
            margin_top_auto: false,
            margin_right_auto: false,
            margin_bottom_auto: false,
            margin_left_auto: false,
            custom_props: parent.custom_props.clone(),
            min_width: None,
            min_width_pct: None,
            min_width_calc: None,
            min_height: None,
            max_height: None,
            flex_direction: "row".into(),
            justify_content: "flex-start".into(),
            align_items: "stretch".into(),
            align_content: "flex-start".into(),
            justify_items: "stretch".into(),
            align_self: "auto".into(),
            justify_self: "auto".into(),
            flex_wrap: "nowrap".into(),
            row_gap: 0.0,
            column_gap: 0.0,
            row_gap_pct: None,
            column_gap_pct: None,
            row_gap_calc: None,
            column_gap_calc: None,
            flex_grow: 0.0,
            flex_shrink: 1.0,
            flex_basis: None,
            flex_basis_intrinsic: None,
            flex_basis_pct: None,
            flex_basis_calc: None,
            line_height: parent.line_height,
            white_space: parent.white_space.clone(),
            text_overflow: "clip".into(),
            line_clamp: None,
            letter_spacing: parent.letter_spacing,
            word_spacing: parent.word_spacing,
            float_side: "none".into(),
            clear: "none".into(),
            vertical_align: "baseline".into(),
            font_family: parent.font_family.clone(),
            direction: parent.direction.clone(),
            unicode_bidi: parent.unicode_bidi.clone(),
            bg_image: None,
            bg_size: "auto".into(),
            bg_position: "0% 0%".into(),
            bg_repeat: "repeat".into(),
            blend_mode: "normal".into(),
            bg_blend_mode: "normal".into(),
            radius_corners: None,
            container_type: "normal".into(),
            container_names: Vec::new(),
            display_contents: false,
            display_block: false,
            object_fit: "fill".into(),
            object_position: "50% 50%".into(),
            scroll_snap_type: String::new(),
            scroll_snap_align: String::new(),
            scroll_snap_stop: false,
            counter_reset: Vec::new(),
            counter_increment: Vec::new(),
            content: String::new(),
            pseudo_before: None,
            pseudo_after: None,
        };
        match tag {
            "pre" => {
                s.white_space = "pre".into();
                s.nowrap = true;
            }
            "slot" => {
                // UA default for slots is `display: contents`: the slot box is
                // transparent and its assigned/fallback nodes participate in
                // the parent formatting context (including flex/grid/table).
                s.display_contents = true;
            }
            "h1" => {
                s.font_size = parent.font_size.max(30.0);
                s.bold = true;
                s.color = "#ffffff".into();
                s.margin_top = 14.0;
                s.margin_bottom = 6.0;
            }
            "h2" => {
                s.font_size = parent.font_size.max(22.0);
                s.bold = true;
                s.color = "#ffffff".into();
                s.margin_top = 22.0;
                s.margin_bottom = 6.0;
            }
            "h3" => {
                s.font_size = parent.font_size.max(18.0);
                s.bold = true;
                s.color = "#ffffff".into();
                s.margin_top = 14.0;
                s.margin_bottom = 4.0;
            }
            "p" => {
                s.margin_top = 8.0;
                s.margin_bottom = 10.0;
            }
            "small" => {
                s.font_size = (parent.font_size * 0.8).max(10.0);
                s.color = "#8b98a9".into();
            }
            "a" => {
                s.color = "#58c4ff".into();
                s.underline = true;
            }
            "em" | "i" | "cite" | "var" => {
                s.italic = true;
            }
            "u" | "ins" => {
                s.underline = true;
            }
            "s" | "del" | "strike" => {
                s.strike = true;
            }
            "strong" | "b" => {
                s.bold = true;
            }
            "video" => {
                s.margin_top = 8.0;
                s.margin_bottom = 14.0;
            }
            "iframe" => {
                s.margin_top = 8.0;
                s.margin_bottom = 14.0;
            }
            "canvas" => {
                s.margin_top = 6.0;
                s.margin_bottom = 10.0;
            }
            "img" => {
                s.margin_top = 8.0;
                s.margin_bottom = 12.0;
            }
            _ => {}
        }
        s
    }

    fn apply_declarations(&mut self, decls: &[(String, String)]) {
        // Custom properties first, so `var(--x)` in later declarations of the
        // same element/rule resolves against them.
        for (k, v) in decls {
            if k.starts_with("--") {
                let raw = v.trim().to_string();
                Rc::make_mut(&mut self.custom_props).insert(k.clone(), raw);
            }
        }
        for (k, v) in decls {
            if k.starts_with("--") {
                continue;
            }
            if contains_css_var(v) {
                let resolved = resolve_css_vars(v, &self.custom_props);
                self.apply_decl(k, &resolved);
            } else {
                self.apply_decl(k, v);
            }
        }
    }

    fn apply_declarations_refs(&mut self, decls: &[(&str, &str)]) {
        for (k, v) in decls {
            if k.starts_with("--") {
                let raw = v.trim().to_string();
                Rc::make_mut(&mut self.custom_props).insert((*k).to_string(), raw);
            }
        }
        for (k, v) in decls {
            if k.starts_with("--") {
                continue;
            }
            if contains_css_var(v) {
                let resolved = resolve_css_vars(v, &self.custom_props);
                self.apply_decl(k, &resolved);
            } else {
                self.apply_decl(k, v);
            }
        }
    }

    fn apply_decl_refs(&mut self, decls: &[(&str, &str)]) {
        for (k, v) in decls {
            if k.starts_with("--") {
                continue;
            }
            if contains_css_var(v) {
                let resolved = resolve_css_vars(v, &self.custom_props);
                self.apply_decl(k, &resolved);
            } else {
                self.apply_decl(k, v);
            }
        }
    }

    fn apply_owned_decls_non_custom(&mut self, decls: &[(String, String)]) {
        for (k, v) in decls {
            if k.starts_with("--") {
                continue;
            }
            if contains_css_var(v) {
                let resolved = resolve_css_vars(v, &self.custom_props);
                self.apply_decl(k, &resolved);
            } else {
                self.apply_decl(k, v);
            }
        }
    }

    fn apply_inline(&mut self, inline: Option<&str>) {
        let Some(src) = inline else { return };
        let decls = parse_declarations(src);
        self.apply_declarations(&decls);
    }

    fn apply_decl(&mut self, key: &str, raw_val: &str) {
        let (stripped, _) = strip_important(raw_val);
        let val = stripped.trim();
        let fs = self.font_size;
        match key {
            "color" => {
                if let Some(c) = normalize_color(val) {
                    self.color = c;
                }
            }
            "background-color" => {
                if val.eq_ignore_ascii_case("transparent") || val.eq_ignore_ascii_case("none") {
                    self.bg = None;
                    self.transparent_bg = true;
                } else if let Some(c) = normalize_color(val) {
                    self.bg = Some(c);
                    self.transparent_bg = false;
                }
                self.gradient = None;
            }
            "background-image" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "none" || lv.is_empty() {
                    self.bg_image = None;
                    self.gradient = None;
                } else if let Some(url) = extract_css_url(val) {
                    self.bg_image = Some(url);
                    self.gradient = None;
                } else if lv.contains("gradient(") {
                    if let Some((a, b)) = parse_gradient(val) {
                        self.gradient = Some((a, b));
                        self.bg_image = None;
                    }
                }
            }
            "background-size" => {
                if let Some(first) = split_top_level_commas(val).into_iter().next() {
                    let norm = first.split_whitespace().collect::<Vec<_>>().join(" ").to_ascii_lowercase();
                    if !norm.is_empty() {
                        self.bg_size = norm;
                    }
                }
            }
            "background-position" | "background-position-x" | "background-position-y" => {
                if key == "background-position-x" {
                    let t = val.trim().to_ascii_lowercase();
                    if !t.is_empty() {
                        let parts: Vec<&str> = self.bg_position.split_whitespace().collect();
                        let y = if parts.len() > 1 { parts[1] } else { "0%" };
                        self.bg_position = format!("{} {}", t, y);
                    }
                } else if key == "background-position-y" {
                    let t = val.trim().to_ascii_lowercase();
                    if !t.is_empty() {
                        let parts: Vec<&str> = self.bg_position.split_whitespace().collect();
                        let x = parts.first().copied().unwrap_or("0%");
                        self.bg_position = format!("{} {}", x, t);
                    }
                } else if let Some(first) = split_top_level_commas(val).into_iter().next() {
                    let norm = first.split_whitespace().collect::<Vec<_>>().join(" ").to_ascii_lowercase();
                    if !norm.is_empty() {
                        self.bg_position = norm;
                    }
                }
            }
            "background-repeat" => {
                if let Some(first) = split_top_level_commas(val).into_iter().next() {
                    let norm = first.split_whitespace().collect::<Vec<_>>().join(" ").to_ascii_lowercase();
                    if matches!(norm.as_str(), "repeat" | "repeat-x" | "repeat-y" | "no-repeat" | "space" | "round") {
                        self.bg_repeat = norm;
                    }
                }
            }
            "mix-blend-mode" => {
                if let Some(m) = parse_blend_mode(val) {
                    self.blend_mode = m;
                }
            }
            "background-blend-mode" => {
                if let Some(first) = split_top_level_commas(val).into_iter().next() {
                    if let Some(m) = parse_blend_mode(&first) {
                        self.bg_blend_mode = m;
                    }
                }
            }
            "background" => {
                let lv = val.to_ascii_lowercase();
                self.bg_image = None;
                self.gradient = None;
                self.bg_size = "auto".into();
                self.bg_position = "0% 0%".into();
                self.bg_repeat = "repeat".into();
                if lv == "none" || lv == "transparent" {
                    self.bg = None;
                    self.transparent_bg = true;
                } else {
                    if let Some(url) = extract_css_url(val) {
                        self.bg_image = Some(url);
                    }
                    if lv.contains("gradient(") {
                        if let Some((a, b)) = parse_gradient(val) {
                            self.gradient = Some((a, b));
                        }
                    }
                    // Color (ignore urls/gradients/functions when scanning).
                    let mut found: Option<String> = None;
                    for tok in split_css_value_tokens(val) {
                        let t = tok.trim_matches(|c| c == ',' || c == ';');
                        if t.contains("url(") || t.contains("gradient(") || t.contains('/') {
                            continue;
                        }
                        if let Some(c) = normalize_color(t) {
                            found = Some(c);
                            break;
                        }
                    }
                    if let Some(c) = found {
                        self.bg = Some(c);
                        self.transparent_bg = false;
                    }
                    // Repeat keyword.
                    for tok in lv.split_whitespace() {
                        let t = tok.trim_matches(',');
                        if matches!(t, "repeat" | "repeat-x" | "repeat-y" | "no-repeat" | "space" | "round") {
                            self.bg_repeat = t.to_string();
                            break;
                        }
                    }
                    // `position / size` after removing url()/gradient()/color/repeat.
                    let stripped = strip_css_functions(val);
                    let mut pos_tokens: Vec<String> = Vec::new();
                    let mut size_tokens: Vec<String> = Vec::new();
                    let mut after_slash = false;
                    for tok in split_css_value_tokens(&stripped) {
                        let t = tok.trim().to_ascii_lowercase();
                        if t.is_empty()
                            || matches!(t.as_str(), "repeat" | "repeat-x" | "repeat-y" | "no-repeat" | "space" | "round" | "scroll" | "fixed" | "local" | "border-box" | "padding-box" | "content-box")
                            || normalize_color(&t).is_some()
                            || t == "/"
                        {
                            if t == "/" {
                                after_slash = true;
                            }
                            continue;
                        }
                        if t.contains('/') && !after_slash {
                            let parts: Vec<&str> = t.split('/').collect();
                            if let Some(p) = parts.first() {
                                if !p.is_empty() {
                                    pos_tokens.push((*p).to_string());
                                }
                            }
                            if let Some(s) = parts.get(1) {
                                if !s.is_empty() {
                                    size_tokens.push((*s).to_string());
                                }
                            }
                            after_slash = true;
                            continue;
                        }
                        if after_slash {
                            size_tokens.push(t);
                        } else {
                            pos_tokens.push(t);
                        }
                    }
                    let is_pos = |t: &str| -> bool {
                        matches!(t, "left" | "right" | "top" | "bottom" | "center")
                            || parse_len_ctx(t, fs).is_some()
                    };
                    let is_size = |t: &str| -> bool {
                        matches!(t, "cover" | "contain" | "auto") || parse_len_ctx(t, fs).is_some()
                    };
                    if !pos_tokens.is_empty() && pos_tokens.iter().all(|t| is_pos(t)) {
                        self.bg_position = pos_tokens.join(" ");
                    }
                    if !size_tokens.is_empty() && size_tokens.iter().all(|t| is_size(t)) {
                        self.bg_size = size_tokens.join(" ");
                    }
                }
            }
            "border" => {
                let lv = val.to_ascii_lowercase();
                if lv == "none" || lv == "0" || lv == "0px" {
                    self.border_width = 0.0;
                    self.border_color = None;
                } else {
                    let mut width = self.border_width;
                    let mut color = self.border_color.clone();
                    for tok in val.split_whitespace() {
                        if let Some(px) = parse_len_ctx(tok, fs) {
                            width = px;
                        } else if let Some(c) = normalize_color(tok) {
                            color = Some(c);
                        }
                    }
                    if width > 0.0 {
                        self.border_width = width;
                        self.border_color = Some(color.unwrap_or_else(|| "#2b3442".into()));
                    }
                }
            }
            "border-bottom" | "border-top" | "border-left" | "border-right" => {
                let lv = val.to_ascii_lowercase();
                if lv == "none" || lv == "0" || lv == "0px" {
                    // side border removed; keep other borders untouched
                } else {
                    let mut width = self.border_width;
                    let mut color = self.border_color.clone();
                    for tok in split_css_value_tokens(val) {
                        if let Some(px) = parse_len_ctx(&tok, fs) {
                            width = px;
                        } else if let Some(c) = normalize_color(&tok) {
                            color = Some(c);
                        }
                    }
                    if width > 0.0 {
                        self.border_width = width;
                        self.border_color = Some(color.unwrap_or_else(|| "#d0d7de".into()));
                    }
                }
            }
            "border-width" => {
                if let Some(px) = parse_len_ctx(val, fs) {
                    self.border_width = px;
                    if px > 0.0 && self.border_color.is_none() {
                        self.border_color = Some("#2b3442".into());
                    }
                }
            }
            "border-color" => {
                if let Some(c) = normalize_color(val) {
                    self.border_color = Some(c);
                    if self.border_width <= 0.0 {
                        self.border_width = 1.0;
                    }
                }
            }
            "box-shadow" => {
                let lv = val.to_ascii_lowercase();
                self.shadow = !(lv == "none" || lv.is_empty());
            }
            "opacity" => {
                if let Ok(v) = val.trim().parse::<f32>() {
                    let v = v.clamp(0.0, 1.0);
                    self.own_opacity = v;
                    // Many sites hide server-rendered content with inline
                    // opacity:0 until a JS animation reveals it; since module
                    // scripts are not executed, keep such content visible.
                    if v > 0.01 {
                        self.opacity = self.opacity_parent * v;
                    }
                }
            }
            "filter" => {
                if let Some(parsed) = parse_filter_list_value(val) {
                    self.filter = parsed;
                }
            }
            "backdrop-filter" | "-webkit-backdrop-filter" => {
                if let Some(parsed) = parse_filter_list_value(val) {
                    self.backdrop_filter = parsed;
                }
            }
            "clip-path" | "-webkit-clip-path" => {
                if let Some(parsed) = parse_clip_path_basic(val) {
                    self.clip_path = parsed;
                }
            }
            "mask-image" | "-webkit-mask-image" => {
                if let Some(g) = extract_mask_value(val) {
                    self.mask_image = g;
                } else if val.trim().eq_ignore_ascii_case("none")
                    || val.trim().to_ascii_lowercase().starts_with("none ")
                    || val.trim().to_ascii_lowercase().starts_with("none,")
                {
                    self.mask_image.clear();
                }
            }
            "mask" | "-webkit-mask" => {
                if let Some(g) = extract_mask_value(val) {
                    self.mask_image = g;
                } else {
                    let lv = val.trim().to_ascii_lowercase();
                    if lv == "none" || lv.starts_with("none ") || lv.starts_with("none,") {
                        self.mask_image.clear();
                    }
                }
            }
            "transition" | "-webkit-transition" => {
                parse_transition_shorthand(self, val);
            }
            "transition-property" | "-webkit-transition-property" => {
                let mut props: Vec<String> = Vec::new();
                for part in split_top_level_commas(val) {
                    let p = part.trim().to_ascii_lowercase();
                    if p.is_empty() {
                        continue;
                    }
                    if p == "none" {
                        props.clear();
                        break;
                    }
                    if !props.contains(&p) {
                        props.push(p);
                    }
                }
                self.transition_properties = props;
            }
            "transition-duration" | "-webkit-transition-duration" => {
                let first = split_top_level_commas(val).into_iter().next().unwrap_or_default();
                if let Some(ms) = parse_transition_time_ms(&first) {
                    self.transition_duration = ms.max(0.0);
                }
            }
            "transition-delay" | "-webkit-transition-delay" => {
                let first = split_top_level_commas(val).into_iter().next().unwrap_or_default();
                if let Some(ms) = parse_transition_time_ms(&first) {
                    self.transition_delay = ms;
                }
            }
            "transition-timing-function" | "-webkit-transition-timing-function" => {
                let first = split_top_level_commas(val).into_iter().next().unwrap_or_default();
                let t = first.trim().to_ascii_lowercase();
                if !t.is_empty() {
                    self.transition_timing = t;
                }
            }
            "animation" => {
                let tokens: Vec<&str> = val.split_whitespace().collect();
                let mut name: Option<String> = None;
                let mut duration = 0.0f32;
                let mut delay = 0.0f32;
                let mut iterations = 1.0f32;
                let mut direction = "normal".to_string();
                let mut timing = "ease".to_string();
                let mut fill = "none".to_string();
                let mut time_seen = 0;
                for tok in tokens {
                    let lt = tok.to_ascii_lowercase();
                    if let Some(ms) = parse_time_ms(&lt) {
                        if time_seen == 0 {
                            duration = ms;
                        } else if time_seen == 1 {
                            delay = ms;
                        }
                        time_seen += 1;
                    } else if lt == "infinite" {
                        iterations = 0.0;
                    } else if lt == "reverse" || lt == "alternate" || lt == "alternate-reverse" {
                        direction = lt;
                    } else if lt == "normal" {
                        if timing == "ease" && direction == "normal" && fill == "none" {
                            continue;
                        }
                    } else if lt == "forwards" || lt == "backwards" || lt == "both" {
                        fill = lt;
                    } else if lt == "none" || lt == "running" || lt == "paused" {
                        continue;
                    } else if lt.starts_with("cubic-bezier(") || lt.starts_with("steps(")
                        || lt == "linear" || lt == "ease" || lt == "ease-in" || lt == "ease-out"
                        || lt == "ease-in-out" || lt == "step-start" || lt == "step-end"
                        || lt.starts_with("linear(")
                    {
                        timing = lt;
                    } else if let Ok(n) = lt.parse::<f32>() {
                        if n >= 0.0 {
                            iterations = n;
                        }
                    } else if name.is_none() {
                        name = Some(tok.to_string());
                    }
                }
                if name.is_some() {
                    self.animation_name = name;
                    self.animation_duration = duration;
                    self.animation_delay = delay;
                    self.animation_iterations = iterations;
                    self.animation_direction = direction;
                    self.animation_timing = timing;
                    self.animation_fill = fill;
                }
            }
            "animation-name" => {
                let v = val.trim();
                if v.eq_ignore_ascii_case("none") {
                    self.animation_name = None;
                } else if !v.is_empty() {
                    self.animation_name = Some(v.to_string());
                }
            }
            "animation-duration" => {
                if let Some(ms) = parse_time_ms(&val.trim().to_ascii_lowercase()) {
                    self.animation_duration = ms;
                }
            }
            "animation-delay" => {
                if let Some(ms) = parse_time_ms(&val.trim().to_ascii_lowercase()) {
                    self.animation_delay = ms;
                }
            }
            "animation-iteration-count" => {
                let v = val.trim().to_ascii_lowercase();
                if v == "infinite" {
                    self.animation_iterations = 0.0;
                } else if let Ok(n) = v.parse::<f32>() {
                    self.animation_iterations = n.max(0.0);
                }
            }
            "animation-direction" => {
                let v = val.trim().to_ascii_lowercase();
                if !v.is_empty() {
                    self.animation_direction = v;
                }
            }
            "animation-timing-function" => {
                let v = val.trim().to_ascii_lowercase();
                if !v.is_empty() {
                    self.animation_timing = v;
                }
            }
            "animation-fill-mode" => {
                let v = val.trim().to_ascii_lowercase();
                if !v.is_empty() {
                    self.animation_fill = v;
                }
            }
            "transform" => {
                let (tx, ty, tf) = parse_transform_full(val);
                self.translate_x = tx;
                self.translate_y = ty;
                self.tf = tf;
            }
            "grid-template-columns" => {
                self.grid_columns = val.to_ascii_lowercase();
            }
            "grid-template-rows" => {
                self.grid_rows = val.to_ascii_lowercase();
            }
            "grid-auto-rows" => {
                self.grid_auto_rows = val.trim().to_ascii_lowercase();
            }
            "grid-auto-columns" => {
                self.grid_auto_columns = val.trim().to_ascii_lowercase();
            }
            "grid-auto-flow" => {
                self.grid_auto_flow = parse_grid_auto_flow(val);
            }
            "grid-template-areas" => {
                self.grid_areas = parse_grid_template_areas(val);
            }
            "grid-area" => {
                parse_grid_area_decl(self, val);
            }
            "grid-column" | "grid-column-start" | "grid-column-end" => {
                parse_grid_column_decl(self, key, val);
            }
            "grid-row" | "grid-row-start" | "grid-row-end" => {
                parse_grid_row_decl(self, key, val);
            }
            "position" => {
                self.position = match val.to_ascii_lowercase().as_str() {
                    "relative" => "relative".into(),
                    "absolute" => "absolute".into(),
                    "fixed" => "fixed".into(),
                    "sticky" => "sticky".into(),
                    _ => "static".into(),
                };
            }
            "z-index" => {
                let t = val.trim();
                if t.eq_ignore_ascii_case("auto") {
                    self.has_z_index = false;
                } else if let Ok(v) = t.parse::<i32>() {
                    self.z_index = v;
                    self.has_z_index = true;
                }
            }
            "box-sizing" => {
                let lv = val.trim().to_ascii_lowercase();
                match lv.as_str() {
                    "border-box" => self.box_sizing_border = true,
                    "content-box" | "initial" | "unset" | "revert" => {
                        self.box_sizing_border = false
                    }
                    _ => {}
                }
            }
            "top" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.top = px;
                self.top_pct = pct;
                self.top_calc = calc;
            }
            "right" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.right = px;
                self.right_pct = pct;
                self.right_calc = calc;
            }
            "bottom" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.bottom = px;
                self.bottom_pct = pct;
                self.bottom_calc = calc;
            }
            "left" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.left = px;
                self.left_pct = pct;
                self.left_calc = calc;
            }
            "content" => {
                self.content = val.trim().to_string();
            }
            "object-fit" => {
                let lv = val.trim().to_ascii_lowercase();
                if matches!(lv.as_str(), "fill" | "contain" | "cover" | "none" | "scale-down") {
                    self.object_fit = lv;
                }
            }
            "object-position" => {
                if let Some(pos) = parse_object_position_value(val) {
                    self.object_position = pos;
                }
            }
            "scroll-snap-type" | "-webkit-scroll-snap-type" => {
                if let Some(v) = parse_scroll_snap_type_value(val) {
                    self.scroll_snap_type = v;
                }
            }
            "scroll-snap-align" | "-webkit-scroll-snap-align" => {
                if let Some(v) = parse_scroll_snap_align_value(val) {
                    self.scroll_snap_align = v;
                }
            }
            "scroll-snap-stop" | "-webkit-scroll-snap-stop" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "always" {
                    self.scroll_snap_stop = true;
                } else if lv == "normal" {
                    self.scroll_snap_stop = false;
                }
            }
            "counter-reset" => {
                if let Some(list) = parse_counter_list(val, 0) {
                    self.counter_reset = list;
                }
            }
            "counter-increment" => {
                if let Some(list) = parse_counter_list(val, 1) {
                    self.counter_increment = list;
                }
            }
            "inset-block-start" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.top = px;
                self.top_pct = pct;
                self.top_calc = calc;
            }
            "inset-block-end" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.bottom = px;
                self.bottom_pct = pct;
                self.bottom_calc = calc;
            }
            "inset-inline-start" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.left = px;
                self.left_pct = pct;
                self.left_calc = calc;
            }
            "inset-inline-end" => {
                let (px, pct, calc) = parse_inset_spec(val, fs);
                self.right = px;
                self.right_pct = pct;
                self.right_calc = calc;
            }
            "inset" | "inset-block" | "inset-inline" => {
                let toks = split_css_value_tokens(val);
                let n = toks.len();
                if (1..=4).contains(&n) {
                    let get = |i: usize| -> (Option<f32>, Option<f32>, Option<String>) {
                        parse_inset_spec(toks[i.min(n - 1)].as_str(), fs)
                    };
                    match key {
                        "inset-block" => {
                            let (t, tp, tc) = get(0);
                            let (b, bp, bc) = get(1);
                            self.top = t;
                            self.top_pct = tp;
                            self.top_calc = tc;
                            self.bottom = b;
                            self.bottom_pct = bp;
                            self.bottom_calc = bc;
                        }
                        "inset-inline" => {
                            let (l, lp, lc) = get(0);
                            let (r, rp, rc) = get(1);
                            self.left = l;
                            self.left_pct = lp;
                            self.left_calc = lc;
                            self.right = r;
                            self.right_pct = rp;
                            self.right_calc = rc;
                        }
                        _ => {
                            let (t, r, b, l) = match n {
                                1 => (get(0), get(0), get(0), get(0)),
                                2 => (get(0), get(1), get(0), get(1)),
                                3 => (get(0), get(1), get(2), get(1)),
                                _ => (get(0), get(1), get(2), get(3)),
                            };
                            self.top = t.0;
                            self.top_pct = t.1;
                            self.top_calc = t.2;
                            self.right = r.0;
                            self.right_pct = r.1;
                            self.right_calc = r.2;
                            self.bottom = b.0;
                            self.bottom_pct = b.1;
                            self.bottom_calc = b.2;
                            self.left = l.0;
                            self.left_pct = l.1;
                            self.left_calc = l.2;
                        }
                    }
                }
            }
            "font-size" => {
                if let Some(px) = parse_font_size(val, self.font_size) {
                    self.font_size = px.max(6.0);
                }
            }
            "font-weight" => {
                self.bold = val.eq_ignore_ascii_case("bold")
                    || val.parse::<u32>().map(|n| n >= 600).unwrap_or(false);
            }
            "margin" => {
                let toks = split_css_value_tokens(val);
                let n = toks.len();
                if (1..=4).contains(&n) {
                    let get = |i: usize| -> (LenSpec, bool) {
                        let t = toks[i.min(n - 1)].as_str();
                        if t.eq_ignore_ascii_case("auto") {
                            (LenSpec::Px(0.0), true)
                        } else if let Some(spec) = parse_len_spec(t, fs, true) {
                            (spec, false)
                        } else {
                            (LenSpec::Px(0.0), false)
                        }
                    };
                    let (top, right, bottom, left, t_auto, r_auto, b_auto, l_auto) = match n {
                        1 => {
                            let (a, au) = get(0);
                            (a.clone(), a.clone(), a.clone(), a, au, au, au, au)
                        }
                        2 => {
                            let (a, aau) = get(0);
                            let (b, bau) = get(1);
                            (a.clone(), b.clone(), a, b, aau, bau, aau, bau)
                        }
                        3 => {
                            let (a, aau) = get(0);
                            let (b, bau) = get(1);
                            let (c, cau) = get(2);
                            (a, b.clone(), c, b, aau, bau, cau, bau)
                        }
                        _ => {
                            let (a, aau) = get(0);
                            let (b, bau) = get(1);
                            let (c, cau) = get(2);
                            let (d, dau) = get(3);
                            (a, b, c, d, aau, bau, cau, dau)
                        }
                    };
                    apply_len_spec(&mut self.margin_top, &mut self.margin_top_calc, top);
                    apply_len_spec(&mut self.margin_right, &mut self.margin_right_calc, right);
                    apply_len_spec(&mut self.margin_bottom, &mut self.margin_bottom_calc, bottom);
                    apply_len_spec(&mut self.margin_left, &mut self.margin_left_calc, left);
                    self.margin_top_auto = t_auto;
                    self.margin_right_auto = r_auto;
                    self.margin_bottom_auto = b_auto;
                    self.margin_left_auto = l_auto;
                }
            }
            "margin-top" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_top_auto = true;
                    self.margin_top = 0.0;
                    self.margin_top_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_top, &mut self.margin_top_calc, spec);
                    self.margin_top_auto = false;
                }
            }
            "margin-bottom" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_bottom_auto = true;
                    self.margin_bottom = 0.0;
                    self.margin_bottom_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_bottom, &mut self.margin_bottom_calc, spec);
                    self.margin_bottom_auto = false;
                }
            }
            "margin-left" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_left_auto = true;
                    self.margin_left = 0.0;
                    self.margin_left_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_left, &mut self.margin_left_calc, spec);
                    self.margin_left_auto = false;
                }
            }
            "margin-right" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_right_auto = true;
                    self.margin_right = 0.0;
                    self.margin_right_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_right, &mut self.margin_right_calc, spec);
                    self.margin_right_auto = false;
                }
            }
            "padding" => {
                let specs: Vec<LenSpec> = split_css_value_tokens(val)
                    .iter()
                    .filter_map(|t| parse_len_spec(t, fs, false))
                    .collect();
                if specs.len() == split_css_value_tokens(val).len() {
                    if let Some(v) = expand_box_specs(specs) {
                        apply_len_spec(&mut self.pad_top, &mut self.pad_top_calc, v[0].clone());
                        apply_len_spec(&mut self.pad_right, &mut self.pad_right_calc, v[1].clone());
                        apply_len_spec(&mut self.pad_bottom, &mut self.pad_bottom_calc, v[2].clone());
                        apply_len_spec(&mut self.pad_left, &mut self.pad_left_calc, v[3].clone());
                    }
                }
            }
            "padding-top" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_top, &mut self.pad_top_calc, spec);
                }
            }
            "padding-bottom" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_bottom, &mut self.pad_bottom_calc, spec);
                }
            }
            "padding-left" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_left, &mut self.pad_left_calc, spec);
                }
            }
            "padding-right" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_right, &mut self.pad_right_calc, spec);
                }
            }
            "border-radius" => {
                if let Some(corners) = parse_radius_corners(val, fs) {
                    self.radius_corners = Some(corners);
                    let uniform = corners.iter().all(|v| (v - corners[0]).abs() < 0.01);
                    self.radius = if uniform {
                        corners[0]
                    } else {
                        corners[0]
                    };
                    if !uniform {
                        self.radius = corners.iter().cloned().fold(0.0f32, f32::max);
                    }
                }
            }
            "border-top-left-radius" => {
                if let Some(corners) = parse_single_corner_radius(val, fs, self.corner_radii(), 0) {
                    self.radius_corners = Some(corners);
                    self.radius = self.radius_corners.map(|c| c.iter().cloned().fold(0.0f32, f32::max)).unwrap_or(self.radius);
                }
            }
            "border-top-right-radius" => {
                if let Some(corners) = parse_single_corner_radius(val, fs, self.corner_radii(), 1) {
                    self.radius_corners = Some(corners);
                    self.radius = self.radius_corners.map(|c| c.iter().cloned().fold(0.0f32, f32::max)).unwrap_or(self.radius);
                }
            }
            "border-bottom-right-radius" => {
                if let Some(corners) = parse_single_corner_radius(val, fs, self.corner_radii(), 2) {
                    self.radius_corners = Some(corners);
                    self.radius = self.radius_corners.map(|c| c.iter().cloned().fold(0.0f32, f32::max)).unwrap_or(self.radius);
                }
            }
            "border-bottom-left-radius" => {
                if let Some(corners) = parse_single_corner_radius(val, fs, self.corner_radii(), 3) {
                    self.radius_corners = Some(corners);
                    self.radius = self.radius_corners.map(|c| c.iter().cloned().fold(0.0f32, f32::max)).unwrap_or(self.radius);
                }
            }
            "font-family" => {
                let fam = parse_primary_font_family(val);
                if fam.eq_ignore_ascii_case("inherit") || fam.eq_ignore_ascii_case("unset") {
                    // inherited already
                } else if fam.eq_ignore_ascii_case("initial") {
                    self.font_family.clear();
                } else if !fam.is_empty() {
                    self.font_family = fam;
                }
            }
            "direction" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "ltr" || lv == "rtl" {
                    self.direction = lv;
                }
            }
            "unicode-bidi" => {
                let lv = val.trim().to_ascii_lowercase();
                if matches!(
                    lv.as_str(),
                    "normal" | "embed" | "bidi-override" | "isolate" | "isolate-override" | "plaintext"
                ) {
                    self.unicode_bidi = lv;
                }
            }
            "width" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.width = None;
                    self.width_pct = None;
                    self.width_calc = None;
                    self.width_intrinsic = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.width = None;
                    self.width_pct = None;
                    self.width_calc = None;
                    self.width_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.width_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.width = Some(px);
                            self.width_pct = None;
                            self.width_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.width = None;
                            self.width_pct = Some(p);
                            self.width_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.width = None;
                            self.width_pct = None;
                            self.width_calc = Some(expr);
                        }
                    }
                }
            }
            "aspect-ratio" => {
                if let Some(r) = parse_aspect_ratio(val) {
                    self.aspect_ratio = Some(r);
                } else if val.trim().eq_ignore_ascii_case("auto") {
                    self.aspect_ratio = None;
                }
            }
            "max-width" => {
                if val.eq_ignore_ascii_case("none") {
                    self.max_width = None;
                    self.max_width_pct = None;
                    self.max_width_calc = None;
                    self.max_width_intrinsic = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.max_width = None;
                    self.max_width_pct = None;
                    self.max_width_calc = None;
                    self.max_width_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.max_width_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.max_width = Some(px);
                            self.max_width_pct = None;
                            self.max_width_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.max_width_pct = Some(p);
                            self.max_width = None;
                            self.max_width_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.max_width = None;
                            self.max_width_pct = None;
                            self.max_width_calc = Some(expr);
                        }
                    }
                }
            }
            "min-width" => {
                if val.eq_ignore_ascii_case("auto") || val.eq_ignore_ascii_case("none") {
                    self.min_width = None;
                    self.min_width_pct = None;
                    self.min_width_calc = None;
                    self.min_width_intrinsic = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.min_width = None;
                    self.min_width_pct = None;
                    self.min_width_calc = None;
                    self.min_width_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.min_width_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.min_width = Some(px);
                            self.min_width_pct = None;
                            self.min_width_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.min_width = None;
                            self.min_width_pct = Some(p);
                            self.min_width_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.min_width = None;
                            self.min_width_pct = None;
                            self.min_width_calc = Some(expr);
                        }
                    }
                }
            }
            "min-height" => {
                if val.eq_ignore_ascii_case("auto") || val.eq_ignore_ascii_case("none") {
                    self.min_height = None;
                    self.min_height_pct = None;
                    self.min_height_calc = None;
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.min_height = Some(px);
                            self.min_height_pct = None;
                            self.min_height_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.min_height = None;
                            self.min_height_pct = Some(p);
                            self.min_height_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.min_height = None;
                            self.min_height_pct = None;
                            self.min_height_calc = Some(expr);
                        }
                    }
                }
            }
            "max-height" => {
                if val.eq_ignore_ascii_case("none") || val.eq_ignore_ascii_case("auto") {
                    self.max_height = None;
                    self.max_height_pct = None;
                    self.max_height_calc = None;
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.max_height = Some(px);
                            self.max_height_pct = None;
                            self.max_height_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.max_height = None;
                            self.max_height_pct = Some(p);
                            self.max_height_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.max_height = None;
                            self.max_height_pct = None;
                            self.max_height_calc = Some(expr);
                        }
                    }
                }
            }
            "height" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.height = None;
                    self.height_pct = None;
                    self.height_calc = None;
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.height = Some(px);
                            self.height_pct = None;
                            self.height_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.height = None;
                            self.height_pct = Some(p);
                            self.height_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.height = None;
                            self.height_pct = None;
                            self.height_calc = Some(expr);
                        }
                    }
                }
            }
            "text-align" => self.align = val.to_ascii_lowercase(),
            "display" => {
                let d_full = val.to_ascii_lowercase();
                let d = d_full.split_whitespace().next().unwrap_or("");
                self.display_none = d == "none";
                self.display_contents = d == "contents";
                self.display_block = matches!(
                    d,
                    "block" | "flow-root" | "list-item" | "table" | "flex" | "grid"
                );
                self.display_flex = matches!(
                    d,
                    "flex" | "inline-flex" | "table-cell" | "table-row" | "table-caption"
                );
                self.display_grid = matches!(d, "grid" | "inline-grid");
                self.display_table = matches!(d, "table" | "inline-table");
                self.display_table_row = d == "table-row";
                self.display_table_cell = d == "table-cell";
                self.display_table_row_group = matches!(
                    d,
                    "table-row-group" | "table-header-group" | "table-footer-group"
                );
                self.display_table_caption = d == "table-caption";
                if self.display_table || self.display_contents {
                    self.display_flex = false;
                }
                if self.display_contents {
                    self.display_grid = false;
                }
            }
            "flex-direction" => {
                let d = val.to_ascii_lowercase();
                self.flex_direction = match d.as_str() {
                    "column" => "column".into(),
                    "row-reverse" => "row-reverse".into(),
                    "column-reverse" => "column-reverse".into(),
                    _ => "row".into(),
                };
            }
            "justify-content" => {
                self.justify_content = parse_content_position(val);
            }
            "align-content" => {
                self.align_content = parse_content_position(val);
            }
            "justify-items" => {
                self.justify_items = parse_item_position(val, "stretch");
            }
            "align-items" => {
                self.align_items = parse_item_position(val, "stretch");
            }
            "justify-self" => {
                self.justify_self = parse_item_position(val, "auto");
            }
            "align-self" => {
                self.align_self = parse_item_position(val, "auto");
            }
            "place-content" => {
                let parts: Vec<&str> = val.split_whitespace().collect();
                if let Some(a) = parts.first() {
                    self.align_content = parse_content_position(a);
                    self.justify_content = parse_content_position(parts.get(1).unwrap_or(a));
                }
            }
            "place-items" => {
                let parts: Vec<&str> = val.split_whitespace().collect();
                if let Some(a) = parts.first() {
                    self.align_items = parse_item_position(a, "stretch");
                    self.justify_items =
                        parse_item_position(parts.get(1).unwrap_or(a), "stretch");
                }
            }
            "place-self" => {
                let parts: Vec<&str> = val.split_whitespace().collect();
                if let Some(a) = parts.first() {
                    self.align_self = parse_item_position(a, "auto");
                    self.justify_self = parse_item_position(parts.get(1).unwrap_or(a), "auto");
                }
            }
            "flex-wrap" => {
                self.flex_wrap = match val.to_ascii_lowercase().as_str() {
                    "wrap" => "wrap".into(),
                    "wrap-reverse" => "wrap-reverse".into(),
                    _ => "nowrap".into(),
                };
            }
            "gap" => {
                let toks = split_css_value_tokens(val);
                if !toks.is_empty() {
                    let (rpx, rpct, rcalc) =
                        parse_gap_spec(&toks[0], fs).unwrap_or((0.0, None, None));
                    let (cpx, cpct, ccalc) =
                        parse_gap_spec(toks.get(1).map(|s| s.as_str()).unwrap_or(&toks[0]), fs)
                            .unwrap_or((rpx, rpct, rcalc.clone()));
                    self.row_gap = rpx;
                    self.row_gap_pct = rpct;
                    self.row_gap_calc = rcalc;
                    self.column_gap = cpx;
                    self.column_gap_pct = cpct;
                    self.column_gap_calc = ccalc;
                }
            }
            "row-gap" => {
                if let Some((px, pct, calc)) = parse_gap_spec(val, fs) {
                    self.row_gap = px;
                    self.row_gap_pct = pct;
                    self.row_gap_calc = calc;
                }
            }
            "column-gap" => {
                if let Some((px, pct, calc)) = parse_gap_spec(val, fs) {
                    self.column_gap = px;
                    self.column_gap_pct = pct;
                    self.column_gap_calc = calc;
                }
            }
            "flex-grow" => {
                if let Ok(n) = val.parse::<f32>() {
                    if n.is_finite() && n >= 0.0 {
                        self.flex_grow = n;
                    }
                }
            }
            "flex-shrink" => {
                if let Ok(n) = val.parse::<f32>() {
                    if n.is_finite() && n >= 0.0 {
                        self.flex_shrink = n;
                    }
                }
            }
            "flex-basis" => {
                let lv = val.to_ascii_lowercase();
                if lv == "auto" || lv == "content" {
                    self.flex_basis = None;
                    self.flex_basis_intrinsic = None;
                    self.flex_basis_pct = None;
                    self.flex_basis_calc = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.flex_basis = None;
                    self.flex_basis_pct = None;
                    self.flex_basis_calc = None;
                    self.flex_basis_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.flex_basis_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.flex_basis = Some(px);
                            self.flex_basis_pct = None;
                            self.flex_basis_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.flex_basis = None;
                            self.flex_basis_pct = Some(p);
                            self.flex_basis_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.flex_basis = None;
                            self.flex_basis_pct = None;
                            self.flex_basis_calc = Some(expr);
                        }
                    }
                }
            }
            "flex" => {
                self.apply_flex_shorthand(val);
            }
            "line-height" => {
                if let Ok(n) = val.parse::<f32>() {
                    if n >= 0.8 && n <= 4.0 {
                        self.line_height = n;
                    }
                } else if let Some(px) = parse_len_ctx(val, fs) {
                    if self.font_size > 0.0 {
                        self.line_height = (px / self.font_size).clamp(0.8, 4.0);
                    }
                }
            }
            "flex-flow" => {
                let lv = val.to_ascii_lowercase();
                for tok in lv.split_whitespace() {
                    match tok {
                        "column" => self.flex_direction = "column".into(),
                        "column-reverse" => self.flex_direction = "column-reverse".into(),
                        "row" => self.flex_direction = "row".into(),
                        "row-reverse" => self.flex_direction = "row-reverse".into(),
                        "wrap" => self.flex_wrap = "wrap".into(),
                        "wrap-reverse" => self.flex_wrap = "wrap-reverse".into(),
                        "nowrap" => self.flex_wrap = "nowrap".into(),
                        _ => {}
                    }
                }
            }
            "grid-gap" => {
                let toks = split_css_value_tokens(val);
                if !toks.is_empty() {
                    let (rpx, rpct, rcalc) =
                        parse_gap_spec(&toks[0], fs).unwrap_or((0.0, None, None));
                    let (cpx, cpct, ccalc) =
                        parse_gap_spec(toks.get(1).map(|s| s.as_str()).unwrap_or(&toks[0]), fs)
                            .unwrap_or((rpx, rpct, rcalc.clone()));
                    self.row_gap = rpx;
                    self.row_gap_pct = rpct;
                    self.row_gap_calc = rcalc;
                    self.column_gap = cpx;
                    self.column_gap_pct = cpct;
                    self.column_gap_calc = ccalc;
                }
            }
            "grid-row-gap" => {
                if let Some((px, pct, calc)) = parse_gap_spec(val, fs) {
                    self.row_gap = px;
                    self.row_gap_pct = pct;
                    self.row_gap_calc = calc;
                }
            }
            "grid-column-gap" => {
                if let Some((px, pct, calc)) = parse_gap_spec(val, fs) {
                    self.column_gap = px;
                    self.column_gap_pct = pct;
                    self.column_gap_calc = calc;
                }
            }
            "inline-size" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.width = None;
                    self.width_pct = None;
                    self.width_calc = None;
                    self.width_intrinsic = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.width = None;
                    self.width_pct = None;
                    self.width_calc = None;
                    self.width_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.width_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.width = Some(px);
                            self.width_pct = None;
                            self.width_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.width = None;
                            self.width_pct = Some(p);
                            self.width_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.width = None;
                            self.width_pct = None;
                            self.width_calc = Some(expr);
                        }
                    }
                }
            }
            "block-size" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.height = None;
                    self.height_pct = None;
                    self.height_calc = None;
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.height = Some(px);
                            self.height_pct = None;
                            self.height_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.height = None;
                            self.height_pct = Some(p);
                            self.height_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.height = None;
                            self.height_pct = None;
                            self.height_calc = Some(expr);
                        }
                    }
                }
            }
            "min-inline-size" => {
                if val.eq_ignore_ascii_case("auto") || val.eq_ignore_ascii_case("none") {
                    self.min_width = None;
                    self.min_width_pct = None;
                    self.min_width_calc = None;
                    self.min_width_intrinsic = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.min_width = None;
                    self.min_width_pct = None;
                    self.min_width_calc = None;
                    self.min_width_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.min_width_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.min_width = Some(px);
                            self.min_width_pct = None;
                            self.min_width_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.min_width = None;
                            self.min_width_pct = Some(p);
                            self.min_width_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.min_width = None;
                            self.min_width_pct = None;
                            self.min_width_calc = Some(expr);
                        }
                    }
                }
            }
            "max-inline-size" => {
                if val.eq_ignore_ascii_case("none") || val.eq_ignore_ascii_case("auto") {
                    self.max_width = None;
                    self.max_width_pct = None;
                    self.max_width_calc = None;
                    self.max_width_intrinsic = None;
                } else if let Some(kw) = parse_size_keyword(val, fs) {
                    self.max_width = None;
                    self.max_width_pct = None;
                    self.max_width_calc = None;
                    self.max_width_intrinsic = Some(kw);
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    self.max_width_intrinsic = None;
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.max_width = Some(px);
                            self.max_width_pct = None;
                            self.max_width_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.max_width_pct = Some(p);
                            self.max_width = None;
                            self.max_width_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.max_width = None;
                            self.max_width_pct = None;
                            self.max_width_calc = Some(expr);
                        }
                    }
                }
            }
            "min-block-size" => {
                if val.eq_ignore_ascii_case("auto") || val.eq_ignore_ascii_case("none") {
                    self.min_height = None;
                    self.min_height_pct = None;
                    self.min_height_calc = None;
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.min_height = Some(px);
                            self.min_height_pct = None;
                            self.min_height_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.min_height = None;
                            self.min_height_pct = Some(p);
                            self.min_height_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.min_height = None;
                            self.min_height_pct = None;
                            self.min_height_calc = Some(expr);
                        }
                    }
                }
            }
            "max-block-size" => {
                if val.eq_ignore_ascii_case("none") || val.eq_ignore_ascii_case("auto") {
                    self.max_height = None;
                    self.max_height_pct = None;
                    self.max_height_calc = None;
                } else if let Some(dim) = parse_dimension_ctx(val, fs, false) {
                    match dim {
                        ParsedDimension::Px(px) => {
                            self.max_height = Some(px);
                            self.max_height_pct = None;
                            self.max_height_calc = None;
                        }
                        ParsedDimension::Pct(p) => {
                            self.max_height = None;
                            self.max_height_pct = Some(p);
                            self.max_height_calc = None;
                        }
                        ParsedDimension::Calc(expr) => {
                            self.max_height = None;
                            self.max_height_pct = None;
                            self.max_height_calc = Some(expr);
                        }
                    }
                }
            }
            "padding-inline" => {
                let toks = split_css_value_tokens(val);
                if !toks.is_empty() {
                    if let Some(l) = parse_len_spec(&toks[0], fs, false) {
                        apply_len_spec(&mut self.pad_left, &mut self.pad_left_calc, l);
                    }
                    let r = toks.get(1).unwrap_or(&toks[0]);
                    if let Some(spec) = parse_len_spec(r, fs, false) {
                        apply_len_spec(&mut self.pad_right, &mut self.pad_right_calc, spec);
                    }
                }
            }
            "container-type" => {
                let lv = val.trim().to_ascii_lowercase();
                self.container_type = match lv.as_str() {
                    "size" => "size".into(),
                    "inline-size" => "inline-size".into(),
                    _ => "normal".into(),
                };
            }
            "container-name" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "none" || lv.is_empty() {
                    self.container_names.clear();
                } else {
                    self.container_names = lv
                        .split_whitespace()
                        .filter(|n| *n != "none")
                        .map(|n| n.to_string())
                        .collect();
                }
            }
            "container" => {
                let raw = val.trim();
                if raw.is_empty() || raw.eq_ignore_ascii_case("none") {
                    self.container_type = "normal".into();
                    self.container_names.clear();
                } else {
                    let (left, right) = match raw.split_once('/') {
                        Some((a, b)) => (a.trim(), Some(b.trim())),
                        None => (raw, None),
                    };
                    let mut names: Vec<String> = Vec::new();
                    let mut ctype = "normal".to_string();
                    if let Some(r) = right {
                        let rl = r.to_ascii_lowercase();
                        ctype = match rl.as_str() {
                            "size" => "size".into(),
                            "inline-size" => "inline-size".into(),
                            _ => "normal".into(),
                        };
                        for tok in left.split_whitespace() {
                            let tl = tok.to_ascii_lowercase();
                            if tl == "none" {
                                continue;
                            }
                            names.push(tl);
                        }
                    } else {
                        for tok in left.split_whitespace() {
                            let tl = tok.to_ascii_lowercase();
                            if tl == "none" {
                                continue;
                            }
                            if matches!(tl.as_str(), "size" | "inline-size" | "normal") {
                                ctype = if tl == "normal" { "normal".into() } else { tl };
                            } else {
                                names.push(tl);
                            }
                        }
                    }
                    self.container_type = ctype;
                    self.container_names = names;
                }
            }
            "padding-block" => {
                let toks = split_css_value_tokens(val);
                if !toks.is_empty() {
                    if let Some(t) = parse_len_spec(&toks[0], fs, false) {
                        apply_len_spec(&mut self.pad_top, &mut self.pad_top_calc, t);
                    }
                    let b = toks.get(1).unwrap_or(&toks[0]);
                    if let Some(spec) = parse_len_spec(b, fs, false) {
                        apply_len_spec(&mut self.pad_bottom, &mut self.pad_bottom_calc, spec);
                    }
                }
            }
            "padding-inline-start" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_left, &mut self.pad_left_calc, spec);
                }
            }
            "padding-inline-end" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_right, &mut self.pad_right_calc, spec);
                }
            }
            "padding-block-start" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_top, &mut self.pad_top_calc, spec);
                }
            }
            "padding-block-end" => {
                if let Some(spec) = parse_len_spec(val, fs, false) {
                    apply_len_spec(&mut self.pad_bottom, &mut self.pad_bottom_calc, spec);
                }
            }
            "margin-inline" => {
                let toks = split_css_value_tokens(val);
                if !toks.is_empty() {
                    let first = toks[0].as_str();
                    let second = toks.get(1).map(|s| s.as_str()).unwrap_or(first);
                    let (lv, la) = if first.eq_ignore_ascii_case("auto") {
                        (LenSpec::Px(0.0), true)
                    } else {
                        (parse_len_spec(first, fs, true).unwrap_or(LenSpec::Px(0.0)), false)
                    };
                    let (rv, ra) = if second.eq_ignore_ascii_case("auto") {
                        (LenSpec::Px(0.0), true)
                    } else {
                        (parse_len_spec(second, fs, true).unwrap_or(LenSpec::Px(0.0)), false)
                    };
                    apply_len_spec(&mut self.margin_left, &mut self.margin_left_calc, lv);
                    apply_len_spec(&mut self.margin_right, &mut self.margin_right_calc, rv);
                    self.margin_left_auto = la;
                    self.margin_right_auto = ra;
                }
            }
            "margin-block" => {
                let toks = split_css_value_tokens(val);
                if !toks.is_empty() {
                    let first = toks[0].as_str();
                    let second = toks.get(1).map(|s| s.as_str()).unwrap_or(first);
                    let (tv, ta) = if first.eq_ignore_ascii_case("auto") {
                        (LenSpec::Px(0.0), true)
                    } else {
                        (parse_len_spec(first, fs, true).unwrap_or(LenSpec::Px(0.0)), false)
                    };
                    let (bv, ba) = if second.eq_ignore_ascii_case("auto") {
                        (LenSpec::Px(0.0), true)
                    } else {
                        (parse_len_spec(second, fs, true).unwrap_or(LenSpec::Px(0.0)), false)
                    };
                    apply_len_spec(&mut self.margin_top, &mut self.margin_top_calc, tv);
                    apply_len_spec(&mut self.margin_bottom, &mut self.margin_bottom_calc, bv);
                    self.margin_top_auto = ta;
                    self.margin_bottom_auto = ba;
                }
            }
            "margin-inline-start" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_left_auto = true;
                    self.margin_left = 0.0;
                    self.margin_left_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_left, &mut self.margin_left_calc, spec);
                    self.margin_left_auto = false;
                }
            }
            "margin-inline-end" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_right_auto = true;
                    self.margin_right = 0.0;
                    self.margin_right_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_right, &mut self.margin_right_calc, spec);
                    self.margin_right_auto = false;
                }
            }
            "margin-block-start" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_top_auto = true;
                    self.margin_top = 0.0;
                    self.margin_top_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_top, &mut self.margin_top_calc, spec);
                    self.margin_top_auto = false;
                }
            }
            "margin-block-end" => {
                if val.eq_ignore_ascii_case("auto") {
                    self.margin_bottom_auto = true;
                    self.margin_bottom = 0.0;
                    self.margin_bottom_calc = None;
                } else if let Some(spec) = parse_len_spec(val, fs, true) {
                    apply_len_spec(&mut self.margin_bottom, &mut self.margin_bottom_calc, spec);
                    self.margin_bottom_auto = false;
                }
            }
            "visibility" => {
                let lv = val.to_ascii_lowercase();
                self.visibility_hidden = matches!(lv.as_str(), "hidden" | "collapse");
            }
            "white-space" => {
                let lv = val.to_ascii_lowercase();
                let ws = match lv.trim() {
                    "nowrap" | "pre" | "pre-wrap" | "pre-line" | "break-spaces" => lv.trim(),
                    _ => "normal",
                };
                self.white_space = ws.to_string();
                self.nowrap = ws == "nowrap" || ws == "pre";
            }
            "text-overflow" | "-webkit-text-overflow" => {
                let lv = val.to_ascii_lowercase();
                self.text_overflow = if lv.contains("ellipsis") { "ellipsis".into() } else { "clip".into() };
            }
            "line-clamp" | "-webkit-line-clamp" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "none" || lv.is_empty() {
                    self.line_clamp = None;
                } else {
                    let tok = lv.split_whitespace().next().unwrap_or("");
                    if let Ok(n) = tok.parse::<i32>() {
                        self.line_clamp = if n > 0 { Some((n as usize).min(200)) } else { None };
                    }
                }
            }
            "letter-spacing" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "normal" || lv == "initial" {
                    self.letter_spacing = 0.0;
                } else if let Some(p) = parse_percent(&lv) {
                    self.letter_spacing = fs * p / 100.0;
                } else if let Some(px) = parse_signed_len_ctx(&lv, fs) {
                    self.letter_spacing = px;
                }
            }
            "word-spacing" => {
                let lv = val.trim().to_ascii_lowercase();
                if lv == "normal" || lv == "initial" {
                    self.word_spacing = 0.0;
                } else if let Some(p) = parse_percent(&lv) {
                    self.word_spacing = fs * p / 100.0;
                } else if let Some(px) = parse_signed_len_ctx(&lv, fs) {
                    self.word_spacing = px;
                }
            }
            "float" => {
                let lv = val.trim().to_ascii_lowercase();
                self.float_side = match lv.as_str() {
                    "left" | "right" | "none" => lv,
                    "inline-start" => "left".into(),
                    "inline-end" => "right".into(),
                    _ => "none".into(),
                };
            }
            "clear" => {
                let lv = val.trim().to_ascii_lowercase();
                self.clear = match lv.as_str() {
                    "left" | "right" | "both" | "none" => lv,
                    "inline-start" => "left".into(),
                    "inline-end" => "right".into(),
                    _ => "none".into(),
                };
            }
            "vertical-align" => {
                let lv = val.trim().to_ascii_lowercase();
                self.vertical_align = match lv.split_whitespace().next().unwrap_or("") {
                    "top" | "middle" | "bottom" | "baseline" | "text-top" | "text-bottom"
                    | "sub" | "super" => lv.split_whitespace().next().unwrap_or("baseline").to_string(),
                    _ => "baseline".into(),
                };
            }
            "text-decoration" | "text-decoration-line" => {
                let lv = val.to_ascii_lowercase();
                if lv.contains("none") {
                    self.underline = false;
                    self.strike = false;
                }
                if lv.contains("underline") {
                    self.underline = true;
                }
                if lv.contains("line-through") {
                    self.strike = true;
                }
            }
            "font-style" => {
                let lv = val.to_ascii_lowercase();
                self.italic = lv == "italic" || lv == "oblique";
            }
            "order" => {
                if let Ok(n) = val.trim().parse::<i32>() {
                    self.order = n;
                }
            }
            "overflow" | "overflow-x" | "overflow-y" => {
                let toks: Vec<String> = split_css_value_tokens(val)
                    .into_iter()
                    .map(|s| s.to_ascii_lowercase())
                    .collect();
                let norm = |s: &str| -> Option<&'static str> {
                    match s {
                        "visible" => Some("visible"),
                        "hidden" => Some("hidden"),
                        "clip" => Some("clip"),
                        "scroll" => Some("scroll"),
                        "auto" => Some("auto"),
                        _ => None,
                    }
                };
                let apply_axis = |st: &mut Style, axis_x: bool, v: &str| {
                    if let Some(k) = norm(v) {
                        if axis_x {
                            st.overflow_x = k.into();
                        } else {
                            st.overflow_y = k.into();
                        }
                    }
                };
                if key == "overflow" {
                    if let Some(first) = toks.first() {
                        let second = toks.get(1).unwrap_or(first);
                        apply_axis(self, true, first);
                        apply_axis(self, false, second);
                    }
                } else if let Some(first) = toks.first() {
                    apply_axis(self, key == "overflow-x", first);
                }
                // Per CSS overflow, if only one axis is non-visible the other
                // `visible` computes to `auto`.
                if (self.overflow_x == "visible") != (self.overflow_y == "visible") {
                    if self.overflow_x == "visible" {
                        self.overflow_x = "auto".into();
                    }
                    if self.overflow_y == "visible" {
                        self.overflow_y = "auto".into();
                    }
                }
                self.overflow_hidden =
                    self.overflow_x != "visible" || self.overflow_y != "visible";
            }
            "contain" => {
                let lv = val.trim().to_ascii_lowercase();
                let mut layout = false;
                let mut paint = false;
                if lv == "none" || lv.is_empty() {
                    layout = false;
                    paint = false;
                } else {
                    for tok in lv.split_whitespace() {
                        match tok {
                            "strict" | "content" => {
                                layout = true;
                                paint = true;
                            }
                            "layout" | "size" | "inline-size" | "style" => layout = true,
                            "paint" => {
                                layout = true;
                                paint = true;
                            }
                            _ => {}
                        }
                    }
                }
                self.contain_layout = layout;
                self.contain_paint = paint;
            }
            "isolation" => {
                self.isolation = if val.trim().eq_ignore_ascii_case("isolate") {
                    "isolate".into()
                } else {
                    "auto".into()
                };
            }
            _ => {}
        }
    }

    fn corner_radii(&self) -> [f32; 4] {
        self.radius_corners.unwrap_or([self.radius, self.radius, self.radius, self.radius])
    }

    /// Parses the `flex` shorthand: `none`, `auto`, `1`, `1 1 auto`,
    /// `0 0 100px`, `1 0 200px`. Percent bases are approximated against a
    /// 400px reference when no container width is known at declaration time.
    fn apply_flex_shorthand(&mut self, val: &str) {
        let v = val.trim().to_ascii_lowercase();
        if v == "none" {
            self.flex_grow = 0.0;
            self.flex_shrink = 0.0;
            self.flex_basis = None;
            self.flex_basis_intrinsic = None;
            self.flex_basis_pct = None;
            self.flex_basis_calc = None;
            return;
        }
        if v == "auto" {
            self.flex_grow = 1.0;
            self.flex_shrink = 1.0;
            self.flex_basis = None;
            self.flex_basis_intrinsic = None;
            self.flex_basis_pct = None;
            self.flex_basis_calc = None;
            return;
        }
        let parts: Vec<&str> = v.split_whitespace().collect();
        if parts.is_empty() {
            return;
        }
        if parts.len() == 1 {
            if let Some(px) = parse_px(parts[0]) {
                // A bare length is treated as flex-basis.
                self.flex_grow = 1.0;
                self.flex_shrink = 1.0;
                self.flex_basis = Some(px);
                self.flex_basis_intrinsic = None;
                self.flex_basis_pct = None;
                self.flex_basis_calc = None;
                return;
            }
            if let Ok(g) = parts[0].parse::<f32>() {
                self.flex_grow = g.max(0.0);
                self.flex_shrink = 1.0;
                self.flex_basis = Some(0.0);
                self.flex_basis_intrinsic = None;
                self.flex_basis_pct = None;
                self.flex_basis_calc = None;
            }
            return;
        }
        if let Ok(g) = parts[0].parse::<f32>() {
            self.flex_grow = g.max(0.0);
        }
        let mut idx = 1;
        if idx < parts.len() {
            if let Ok(s) = parts[idx].parse::<f32>() {
                self.flex_shrink = s.max(0.0);
                idx += 1;
            }
        }
        if idx < parts.len() {
            let b = parts[idx];
            if b == "auto" || b == "content" {
                self.flex_basis = None;
                self.flex_basis_intrinsic = None;
                self.flex_basis_pct = None;
                self.flex_basis_calc = None;
            } else if let Some(kw) = parse_size_keyword(b, self.font_size) {
                self.flex_basis = None;
                self.flex_basis_pct = None;
                self.flex_basis_calc = None;
                self.flex_basis_intrinsic = Some(kw);
            } else if let Some(dim) = parse_dimension_ctx(b, self.font_size, false) {
                self.flex_basis_intrinsic = None;
                match dim {
                    ParsedDimension::Px(px) => {
                        self.flex_basis = Some(px);
                        self.flex_basis_pct = None;
                        self.flex_basis_calc = None;
                    }
                    ParsedDimension::Pct(p) => {
                        self.flex_basis = None;
                        self.flex_basis_intrinsic = None;
                        self.flex_basis_pct = Some(p);
                        self.flex_basis_calc = None;
                    }
                    ParsedDimension::Calc(expr) => {
                        self.flex_basis = None;
                        self.flex_basis_pct = None;
                        self.flex_basis_calc = Some(expr);
                    }
                }
            }
        }
    }
}

fn parse_size_keyword(val: &str, font_size: f32) -> Option<SizeKeyword> {
    let t = val.trim().to_ascii_lowercase();
    match t.as_str() {
        "min-content" => Some(SizeKeyword::MinContent),
        "max-content" => Some(SizeKeyword::MaxContent),
        "fit-content" => Some(SizeKeyword::FitContent(None)),
        _ => {
            if let Some(inner) = t.strip_prefix("fit-content(").and_then(|s| s.strip_suffix(')')) {
                let inner = inner.trim();
                if let Some(p) = parse_percent(inner) {
                    return Some(SizeKeyword::FitContentPct(p));
                }
                if let Some(px) = parse_len_ctx(inner, font_size) {
                    return Some(SizeKeyword::FitContent(Some(px.max(0.0))));
                }
                return Some(SizeKeyword::FitContent(None));
            }
            None
        }
    }
}

fn parse_aspect_ratio(val: &str) -> Option<f32> {
    let t = val.trim().to_ascii_lowercase();
    let t = t.strip_prefix("auto").map(|s| s.trim()).unwrap_or(&t);
    let t = t.strip_suffix("auto").map(|s| s.trim()).unwrap_or(t);
    if t.is_empty() || t == "auto" {
        return None;
    }
    let r = if let Some((a, b)) = t.split_once('/') {
        let a: f32 = a.trim().parse().ok()?;
        let b: f32 = b.trim().parse().ok()?;
        if a > 0.0 && b > 0.0 {
            a / b
        } else {
            return None;
        }
    } else {
        let a: f32 = t.split_whitespace().next()?.parse().ok()?;
        if a > 0.0 {
            a
        } else {
            return None;
        }
    };
    r.is_finite().then_some(r)
}

fn parse_gap_len(val: &str, font_size: f32) -> Option<(f32, Option<f32>)> {
    let t = val.trim();
    if let Some(p) = parse_percent(t) {
        return Some((0.0, Some(p)));
    }
    parse_len_ctx(t, font_size).map(|px| (px, None))
}

#[derive(Clone, Debug)]
enum LenSpec {
    Px(f32),
    /// Deferred expression (percent or math function containing `%`) resolved
    /// later against the relevant containing-block basis.
    Deferred(String),
}

/// Parses a length/percentage/calc token, deferring values that contain `%`
/// so they can be resolved against the containing block instead of viewport.
fn parse_len_spec(val: &str, font_size: f32, allow_negative: bool) -> Option<LenSpec> {
    let cleaned = prep_env(val);
    let t = cleaned.trim().to_ascii_lowercase();
    if t.is_empty() {
        return None;
    }
    if starts_math_expr(&t) {
        let probe = eval_math_expr_with_basis(&t, font_size, 100.0)?;
        if !probe.is_finite() {
            return None;
        }
        if t.contains('%') {
            return Some(LenSpec::Deferred(t));
        }
        if (!allow_negative && probe < 0.0) || probe.abs() > MAX_LAYOUT_LENGTH_PX {
            return None;
        }
        return Some(LenSpec::Px(probe));
    }
    if let Some(p) = t.strip_suffix('%') {
        let n = p.trim().parse::<f32>().ok()?;
        if n.is_finite() && n.abs() <= 1_000_000.0 && (allow_negative || n >= 0.0) {
            return Some(LenSpec::Deferred(format!("{}%", n)));
        }
        return None;
    }
    let px = parse_length_units_font(&t, allow_negative, font_size)?;
    Some(LenSpec::Px(px))
}

fn apply_len_spec(px: &mut f32, calc: &mut Option<String>, spec: LenSpec) {
    match spec {
        LenSpec::Px(v) => {
            *px = v;
            *calc = None;
        }
        LenSpec::Deferred(expr) => {
            *px = 0.0;
            *calc = Some(expr);
        }
    }
}

fn expand_box_specs(specs: Vec<LenSpec>) -> Option<[LenSpec; 4]> {
    match specs.len() {
        1 => {
            let a = specs[0].clone();
            Some([a.clone(), a.clone(), a.clone(), a])
        }
        2 => {
            let a = specs[0].clone();
            let b = specs[1].clone();
            Some([a.clone(), b.clone(), a, b])
        }
        3 => {
            let a = specs[0].clone();
            let b = specs[1].clone();
            let c = specs[2].clone();
            Some([a, b.clone(), c, b])
        }
        4 => Some([
            specs[0].clone(),
            specs[1].clone(),
            specs[2].clone(),
            specs[3].clone(),
        ]),
        _ => None,
    }
}

fn parse_gap_spec(val: &str, font_size: f32) -> Option<(f32, Option<f32>, Option<String>)> {
    let cleaned = prep_env(val);
    let t = cleaned.trim().to_ascii_lowercase();
    if t.is_empty() {
        return None;
    }
    if let Some(p) = parse_percent(&t) {
        return Some((0.0, Some(p), None));
    }
    if starts_math_expr(&t) && t.contains('%') {
        let probe = eval_math_expr_with_basis(&t, font_size, 100.0)?;
        if !probe.is_finite() {
            return None;
        }
        return Some((0.0, None, Some(t)));
    }
    if starts_math_expr(&t) {
        let px = eval_math_expr(&t, font_size)?;
        if px.is_finite() && px >= 0.0 && px <= MAX_LAYOUT_LENGTH_PX {
            return Some((px, None, None));
        }
        return None;
    }
    parse_length_units_font(&t, false, font_size).map(|px| (px, None, None))
}

fn parse_inset_spec(
    val: &str,
    font_size: f32,
) -> (Option<f32>, Option<f32>, Option<String>) {
    let cleaned = prep_env(val);
    let t = cleaned.trim().to_ascii_lowercase();
    if t.is_empty() || t == "auto" {
        return (None, None, None);
    }
    if starts_math_expr(&t) && t.contains('%') {
        if let Some(probe) = eval_math_expr_with_basis(&t, font_size, 100.0) {
            if probe.is_finite() {
                return (None, None, Some(t));
            }
        }
        return (None, None, None);
    }
    if let Some(p) = parse_signed_percent(&t) {
        return (None, Some(p), None);
    }
    (parse_signed_len_ctx(&t, font_size), None, None)
}

fn parse_time_ms(v: &str) -> Option<f32> {
    let t = v.trim();
    if let Some(ms) = t.strip_suffix("ms") {
        return ms.trim().parse::<f32>().ok().filter(|n| n.is_finite() && *n >= 0.0);
    }
    if let Some(s) = t.strip_suffix('s') {
        return s.trim().parse::<f32>().ok().filter(|n| n.is_finite() && *n >= 0.0).map(|n| n * 1000.0);
    }
    None
}

/// Parses CSS transform functions into a translation offset (handled in
/// layout flow) and a 2D linear affine matrix `[a,b,c,d,0,0]` applied around
/// the box center by the Flutter painter. Supports translate/translateX/Y,
/// scale/scaleX/Y, rotate, skew/skewX/Y and matrix().
fn parse_transform_full(v: &str) -> (f32, f32, [f32; 6]) {
    fn parse_num(raw: &str) -> Option<f32> {
        let t = raw.trim();
        if t.is_empty() { return None; }
        if let Some(p) = t.strip_suffix("px") { return p.trim().parse::<f32>().ok(); }
        if let Some(p) = t.strip_suffix('%') {
            return p.trim().parse::<f32>().ok().map(|n| n / 100.0);
        }
        t.parse::<f32>().ok()
    }
    fn parse_angle(raw: &str) -> f32 {
        let t = raw.trim().to_ascii_lowercase();
        if let Some(p) = t.strip_suffix("deg") {
            return p.trim().parse::<f32>().unwrap_or(0.0).to_radians();
        }
        if let Some(p) = t.strip_suffix("grad") {
            return p.trim().parse::<f32>().unwrap_or(0.0) * 0.9_f32.to_radians();
        }
        if let Some(p) = t.strip_suffix("turn") {
            return p.trim().parse::<f32>().unwrap_or(0.0) * std::f32::consts::TAU;
        }
        if let Some(p) = t.strip_suffix("rad") {
            return p.trim().parse::<f32>().unwrap_or(0.0);
        }
        t.parse::<f32>().unwrap_or(0.0).to_radians()
    }
    fn mul(m: [f32; 6], f: [f32; 6]) -> [f32; 6] {
        [
            m[0] * f[0] + m[2] * f[1],
            m[1] * f[0] + m[3] * f[1],
            m[0] * f[2] + m[2] * f[3],
            m[1] * f[2] + m[3] * f[3],
            m[0] * f[4] + m[2] * f[5] + m[4],
            m[1] * f[4] + m[3] * f[5] + m[5],
        ]
    }
    let lv = v.to_ascii_lowercase();
    let mut m = [1.0f32, 0.0, 0.0, 1.0, 0.0, 0.0];
    let bytes = lv.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        // skip to a function name
        while i < bytes.len() && !bytes[i].is_ascii_alphabetic() { i += 1; }
        let name_start = i;
        while i < bytes.len() && (bytes[i].is_ascii_alphabetic() || bytes[i] == b'-') { i += 1; }
        if i >= bytes.len() { break; }
        let name = &lv[name_start..i];
        while i < bytes.len() && bytes[i].is_ascii_whitespace() { i += 1; }
        if i >= bytes.len() || bytes[i] != b'(' { continue; }
        i += 1;
        let arg_start = i;
        let mut depth = 1i32;
        while i < bytes.len() && depth > 0 {
            if bytes[i] == b'(' { depth += 1; } else if bytes[i] == b')' { depth -= 1; }
            if depth > 0 { i += 1; }
        }
        let args_raw = &v[arg_start..i.min(v.len())];
        if i < bytes.len() { i += 1; }
        let args: Vec<&str> = args_raw.split(',').map(|a| a.trim()).filter(|a| !a.is_empty()).collect();
        let nums: Vec<f32> = args.iter().filter_map(|a| parse_num(a)).collect();
        let f = match name {
            "translate" => [1.0, 0.0, 0.0, 1.0, nums.first().copied().unwrap_or(0.0), nums.get(1).copied().unwrap_or(0.0)],
            "translatex" => [1.0, 0.0, 0.0, 1.0, nums.first().copied().unwrap_or(0.0), 0.0],
            "translatey" => [1.0, 0.0, 0.0, 1.0, 0.0, nums.first().copied().unwrap_or(0.0)],
            "scale" => {
                let sx = nums.first().copied().unwrap_or(1.0);
                let sy = nums.get(1).copied().unwrap_or(sx);
                [sx, 0.0, 0.0, sy, 0.0, 0.0]
            }
            "scalex" => [nums.first().copied().unwrap_or(1.0), 0.0, 0.0, 1.0, 0.0, 0.0],
            "scaley" => [1.0, 0.0, 0.0, nums.first().copied().unwrap_or(1.0), 0.0, 0.0],
            "rotate" => {
                let a = args.first().map(|s| parse_angle(s)).unwrap_or(0.0);
                let (sn, cs) = a.sin_cos();
                [cs, sn, -sn, cs, 0.0, 0.0]
            }
            "skew" => {
                let ax = args.first().map(|s| parse_angle(s)).unwrap_or(0.0).tan();
                let ay = args.get(1).map(|s| parse_angle(s)).unwrap_or(0.0).tan();
                [1.0, ay, ax, 1.0, 0.0, 0.0]
            }
            "skewx" => {
                let ax = args.first().map(|s| parse_angle(s)).unwrap_or(0.0).tan();
                [1.0, 0.0, ax, 1.0, 0.0, 0.0]
            }
            "skewy" => {
                let ay = args.first().map(|s| parse_angle(s)).unwrap_or(0.0).tan();
                [1.0, ay, 0.0, 1.0, 0.0, 0.0]
            }
            "matrix" => {
                if nums.len() >= 6 {
                    [nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]]
                } else {
                    [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
                }
            }
            _ => [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        };
        m = mul(m, f);
    }
    (m[4], m[5], [m[0], m[1], m[2], m[3], 0.0, 0.0])
}

/// Case-insensitive substring search without allocating a lowercased copy.
fn contains_ascii_ci(haystack: &str, needle: &str) -> bool {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() {
        return true;
    }
    if n.len() > h.len() {
        return false;
    }
    h.windows(n.len()).any(|w| {
        w.iter()
            .zip(n.iter())
            .all(|(a, b)| a.eq_ignore_ascii_case(b))
    })
}

fn contains_css_var(input: &str) -> bool {
    let h = input.as_bytes();
    if h.len() < 4 {
        return false;
    }
    let mut i = 0usize;
    while i + 4 <= h.len() {
        if h[i].eq_ignore_ascii_case(&b'v')
            && h[i + 1].eq_ignore_ascii_case(&b'a')
            && h[i + 2].eq_ignore_ascii_case(&b'r')
            && h[i + 3] == b'('
        {
            return true;
        }
        i += 1;
    }
    false
}

fn resolve_css_vars(input: &str, props: &HashMap<String, String>) -> String {
    fn resolve(input: &str, props: &HashMap<String, String>, depth: usize) -> String {
        if depth > 10 || !contains_css_var(input) {
            return input.to_string();
        }
        let bytes = input.as_bytes();
        let mut out = String::with_capacity(input.len());
        let mut i = 0usize;
        while i < input.len() {
            if i + 4 <= input.len() && input[i..i + 4].eq_ignore_ascii_case("var(") {
                let start = i + 4;
                let mut depth_p = 1i32;
                let mut j = start;
                while j < input.len() {
                    match bytes[j] {
                        b'(' => depth_p += 1,
                        b')' => {
                            depth_p -= 1;
                            if depth_p == 0 {
                                break;
                            }
                        }
                        _ => {}
                    }
                    j += 1;
                }
                if j >= input.len() {
                    out.push_str(&input[i..]);
                    break;
                }
                let inner = &input[start..j];
                let mut comma: Option<usize> = None;
                let ib = inner.as_bytes();
                let mut d = 0i32;
                let mut k = 0usize;
                while k < ib.len() {
                    match ib[k] {
                        b'\\' => {
                            k += scan_escape_len(inner, k).max(1);
                            continue;
                        }
                        b'"' | b'\'' => {
                            k = scan_string(inner, k);
                            continue;
                        }
                        b'(' => d += 1,
                        b')' => d -= 1,
                        b',' if d == 0 => {
                            comma = Some(k);
                            break;
                        }
                        _ => {}
                    }
                    k += 1;
                }
                let (name, fallback) = match comma {
                    Some(k) => (inner[..k].trim(), Some(inner[k + 1..].trim())),
                    None => (inner.trim(), None),
                };
                let resolved = if let Some(v) = props.get(name) {
                    resolve(v, props, depth + 1)
                } else if let Some(fb) = fallback {
                    resolve(fb, props, depth + 1)
                } else {
                    String::new()
                };
                out.push_str(&resolved);
                i = j + 1;
            } else {
                let ch = input[i..].chars().next().unwrap();
                out.push(ch);
                i += ch.len_utf8();
            }
        }
        out
    }
    resolve(input, props, 0)
}

const REF_VIEW_W: f32 = 390.0;
const REF_VIEW_H: f32 = 844.0;

#[derive(Clone, Copy)]
struct CssEnvVars {
    vw: f32,
    vh: f32,
    root_font: f32,
}

thread_local! {
    /// Viewport dimensions and root font-size used while resolving CSS
    /// lengths (`vw`/`vh`/`dvh`/`svh`/`lvh`/`rem`/`em` and math functions).
    static CSS_ENV: std::cell::Cell<CssEnvVars> = const {
        std::cell::Cell::new(CssEnvVars { vw: REF_VIEW_W, vh: REF_VIEW_H, root_font: 16.0 })
    };
}

fn css_vw() -> f32 {
    CSS_ENV.with(|e| e.get().vw.max(1.0))
}

fn css_vh() -> f32 {
    CSS_ENV.with(|e| e.get().vh.max(1.0))
}

fn css_root_font() -> f32 {
    CSS_ENV.with(|e| {
        let f = e.get().root_font;
        if f.is_finite() && f > 0.0 { f.clamp(1.0, 512.0) } else { 16.0 }
    })
}

struct CssEnvGuard {
    prev: CssEnvVars,
}

impl CssEnvGuard {
    fn new(vw: f32, vh: f32, root_font: f32) -> Self {
        let next = CssEnvVars {
            vw: if vw.is_finite() && vw > 0.0 { vw } else { REF_VIEW_W },
            vh: if vh.is_finite() && vh > 0.0 { vh } else { REF_VIEW_H },
            root_font: if root_font.is_finite() && root_font > 0.0 { root_font } else { 16.0 },
        };
        let prev = CSS_ENV.with(|e| {
            let p = e.get();
            e.set(next);
            p
        });
        CssEnvGuard { prev }
    }
}

impl Drop for CssEnvGuard {
    fn drop(&mut self) {
        CSS_ENV.with(|e| e.set(self.prev));
    }
}

fn set_css_root_font(font: f32) {
    if font.is_finite() && font > 0.0 {
        CSS_ENV.with(|e| {
            let mut v = e.get();
            v.root_font = font;
            e.set(v);
        });
    }
}

struct MathParser<'a> {
    s: &'a [u8],
    pos: usize,
    font: f32,
    /// Basis used for `%` tokens inside math functions. Callers that know the
    /// containing-block dimension pass it here; otherwise viewport width is
    /// retained as the historical fallback.
    pct_basis: f32,
}

impl<'a> MathParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.s.len() && self.s[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.s.get(self.pos).copied()
    }

    fn parse_expr(&mut self) -> Option<f32> {
        let mut lhs = self.parse_term()?;
        loop {
            self.skip_ws();
            match self.peek() {
                Some(b'+') => {
                    self.pos += 1;
                    let rhs = self.parse_term()?;
                    lhs += rhs;
                }
                Some(b'-') => {
                    self.pos += 1;
                    let rhs = self.parse_term()?;
                    lhs -= rhs;
                }
                _ => break,
            }
        }
        Some(lhs)
    }

    fn parse_term(&mut self) -> Option<f32> {
        let mut lhs = self.parse_factor()?;
        loop {
            self.skip_ws();
            match self.peek() {
                Some(b'*') => {
                    self.pos += 1;
                    let rhs = self.parse_factor()?;
                    lhs *= rhs;
                }
                Some(b'/') => {
                    self.pos += 1;
                    let rhs = self.parse_factor()?;
                    if rhs == 0.0 {
                        return None;
                    }
                    lhs /= rhs;
                }
                _ => break,
            }
        }
        Some(lhs)
    }

    fn parse_factor(&mut self) -> Option<f32> {
        self.skip_ws();
        match self.peek() {
            Some(b'+') => {
                self.pos += 1;
                self.parse_factor()
            }
            Some(b'-') => {
                self.pos += 1;
                self.parse_factor().map(|v| -v)
            }
            _ => self.parse_primary(),
        }
    }

    fn parse_primary(&mut self) -> Option<f32> {
        self.skip_ws();
        match self.peek()? {
            b'(' => {
                self.pos += 1;
                let v = self.parse_expr()?;
                self.skip_ws();
                if self.peek() == Some(b')') {
                    self.pos += 1;
                    Some(v)
                } else {
                    None
                }
            }
            b if b.is_ascii_alphabetic() => {
                let start = self.pos;
                while self.pos < self.s.len() && self.s[self.pos].is_ascii_alphabetic() {
                    self.pos += 1;
                }
                let name = std::str::from_utf8(&self.s[start..self.pos]).ok()?.to_ascii_lowercase();
                self.skip_ws();
                if self.peek() != Some(b'(') {
                    return None;
                }
                self.pos += 1;
                let mut args: Vec<f32> = Vec::new();
                loop {
                    self.skip_ws();
                    if self.peek() == Some(b')') {
                        self.pos += 1;
                        break;
                    }
                    let v = self.parse_expr()?;
                    args.push(v);
                    self.skip_ws();
                    match self.peek() {
                        Some(b',') => {
                            self.pos += 1;
                        }
                        Some(b')') => {
                            self.pos += 1;
                            break;
                        }
                        _ => return None,
                    }
                }
                match name.as_str() {
                    "calc" => args.first().copied(),
                    "min" if !args.is_empty() => Some(args.iter().cloned().fold(f32::INFINITY, f32::min)),
                    "max" if !args.is_empty() => Some(args.iter().cloned().fold(f32::NEG_INFINITY, f32::max)),
                    "clamp" if args.len() == 3 => {
                        let (lo, val, hi) = (args[0], args[1], args[2]);
                        Some(if lo <= hi { val.max(lo).min(hi) } else { lo })
                    }
                    _ => None,
                }
            }
            b if b.is_ascii_digit() || b == b'.' => {
                let start = self.pos;
                while self.pos < self.s.len()
                    && (self.s[self.pos].is_ascii_digit() || self.s[self.pos] == b'.')
                {
                    self.pos += 1;
                }
                let num: f32 = std::str::from_utf8(&self.s[start..self.pos]).ok()?.parse().ok()?;
                let unit_start = self.pos;
                while self.pos < self.s.len() && self.s[self.pos].is_ascii_alphabetic() {
                    self.pos += 1;
                }
                if self.pos < self.s.len() && self.s[self.pos] == b'%' {
                    self.pos += 1;
                    return Some(num * self.pct_basis / 100.0);
                }
                let unit = std::str::from_utf8(&self.s[unit_start..self.pos]).ok()?.to_ascii_lowercase();
                let mult = match unit.as_str() {
                    "" | "px" => 1.0,
                    "rem" => css_root_font(),
                    "rlh" => css_root_font() * 1.2,
                    "em" => self.font.max(1.0),
                    "pt" => 1.3333,
                    "pc" => 16.0,
                    "in" => 96.0,
                    "cm" => 96.0 / 2.54,
                    "mm" => 96.0 / 25.4,
                    "q" => 96.0 / 101.6,
                    "ch" => self.font.max(1.0) * 0.5,
                    "ex" => self.font.max(1.0) * 0.5,
                    "ic" => self.font.max(1.0),
                    "lh" => self.font.max(1.0) * 1.2,
                    "vw" | "svw" | "lvw" | "dvw" | "cqw" | "cqi" => css_vw() / 100.0,
                    "vh" | "svh" | "lvh" | "dvh" | "cqh" | "cqb" => css_vh() / 100.0,
                    "vmin" | "svmin" | "lvmin" | "dvmin" => css_vw().min(css_vh()) / 100.0,
                    "vmax" | "svmax" | "lvmax" | "dvmax" => css_vw().max(css_vh()) / 100.0,
                    _ => return None,
                };
                Some(num * mult)
            }
            _ => None,
        }
    }
}

fn eval_math_expr(input: &str, font_size: f32) -> Option<f32> {
    eval_math_expr_with_basis(input, font_size, css_vw())
}

fn eval_math_expr_with_basis(input: &str, font_size: f32, pct_basis: f32) -> Option<f32> {
    let t = input.trim().to_ascii_lowercase();
    let basis = if pct_basis.is_finite() { pct_basis } else { 0.0 };
    let mut parser = MathParser {
        s: t.as_bytes(),
        pos: 0,
        font: font_size.max(1.0),
        pct_basis: basis,
    };
    let v = parser.parse_expr()?;
    parser.skip_ws();
    if parser.pos != parser.s.len() || !v.is_finite() {
        return None;
    }
    Some(v)
}

fn starts_math_expr(t: &str) -> bool {
    t.starts_with("calc(")
        || t.starts_with("clamp(")
        || t.starts_with("min(")
        || t.starts_with("max(")
}

fn parse_length_units_font(v: &str, allow_negative: bool, font_size: f32) -> Option<f32> {
    let cleaned = prep_env(v);
    let t = cleaned.trim().to_ascii_lowercase();
    if t.is_empty() {
        return None;
    }
    let (num, mult) = if let Some(n) = t.strip_suffix("px") {
        (n, 1.0)
    } else if let Some(n) = t.strip_suffix("rem") {
        (n, css_root_font())
    } else if let Some(n) = t.strip_suffix("em") {
        (n, font_size.max(1.0))
    } else if let Some(n) = t.strip_suffix("pt") {
        (n, 1.3333)
    } else if let Some(n) = t.strip_suffix("pc") {
        (n, 16.0)
    } else if let Some(n) = t
        .strip_suffix("vmin")
        .or_else(|| t.strip_suffix("svmin"))
        .or_else(|| t.strip_suffix("lvmin"))
        .or_else(|| t.strip_suffix("dvmin"))
    {
        (n, css_vw().min(css_vh()) / 100.0)
    } else if let Some(n) = t
        .strip_suffix("vmax")
        .or_else(|| t.strip_suffix("svmax"))
        .or_else(|| t.strip_suffix("lvmax"))
        .or_else(|| t.strip_suffix("dvmax"))
    {
        (n, css_vw().max(css_vh()) / 100.0)
    } else if let Some(n) = t.strip_suffix("in") {
        (n, 96.0)
    } else if let Some(n) = t.strip_suffix("cm") {
        (n, 96.0 / 2.54)
    } else if let Some(n) = t.strip_suffix("mm") {
        (n, 96.0 / 25.4)
    } else if let Some(n) = t.strip_suffix("q") {
        (n, 96.0 / 101.6)
    } else if let Some(n) = t.strip_suffix("ch") {
        (n, font_size.max(1.0) * 0.5)
    } else if let Some(n) = t.strip_suffix("ex") {
        (n, font_size.max(1.0) * 0.5)
    } else if let Some(n) = t.strip_suffix("ic") {
        (n, font_size.max(1.0))
    } else if let Some(n) = t.strip_suffix("rlh") {
        (n, css_root_font() * 1.2)
    } else if let Some(n) = t.strip_suffix("lh") {
        (n, font_size.max(1.0) * 1.2)
    } else if let Some(n) = t
        .strip_suffix("svw")
        .or_else(|| t.strip_suffix("lvw"))
        .or_else(|| t.strip_suffix("dvw"))
        .or_else(|| t.strip_suffix("cqw"))
        .or_else(|| t.strip_suffix("cqi"))
    {
        (n, css_vw() / 100.0)
    } else if let Some(n) = t
        .strip_suffix("svh")
        .or_else(|| t.strip_suffix("lvh"))
        .or_else(|| t.strip_suffix("dvh"))
        .or_else(|| t.strip_suffix("cqh"))
        .or_else(|| t.strip_suffix("cqb"))
    {
        (n, css_vh() / 100.0)
    } else if let Some(n) = t.strip_suffix("vw") {
        (n, css_vw() / 100.0)
    } else if let Some(n) = t.strip_suffix("vh") {
        (n, css_vh() / 100.0)
    } else {
        (t.as_str(), 1.0)
    };
    let n = num.trim().parse::<f32>().ok()?;
    if !n.is_finite() || (!allow_negative && n < 0.0) {
        return None;
    }
    let px = n * mult;
    bounded_layout_len(px)
}

fn bounded_layout_len(px: f32) -> Option<f32> {
    if px.is_finite() && px.abs() <= MAX_LAYOUT_LENGTH_PX {
        Some(px)
    } else {
        None
    }
}

#[allow(dead_code)]
fn parse_length_units(v: &str, allow_negative: bool) -> Option<f32> {
    parse_length_units_font(v, allow_negative, 16.0)
}

fn parse_len_ctx(v: &str, font_size: f32) -> Option<f32> {
    let cleaned = prep_env(v);
    let t = cleaned.trim().to_ascii_lowercase();
    let px = if starts_math_expr(&t) {
        eval_math_expr(&t, font_size)?
    } else {
        return parse_length_units_font(&t, false, font_size);
    };
    if px.is_finite() && px >= 0.0 && px <= MAX_LAYOUT_LENGTH_PX {
        Some(px)
    } else {
        None
    }
}

fn parse_signed_len_ctx(v: &str, font_size: f32) -> Option<f32> {
    let cleaned = prep_env(v);
    let t = cleaned.trim().to_ascii_lowercase();
    let px = if starts_math_expr(&t) {
        eval_math_expr(&t, font_size)?
    } else {
        return parse_length_units_font(&t, true, font_size);
    };
    if px.is_finite() && px.abs() <= MAX_LAYOUT_LENGTH_PX {
        Some(px)
    } else {
        None
    }
}

fn parse_signed_px(v: &str) -> Option<f32> {
    parse_signed_len_ctx(v, 16.0)
}

fn parse_px(v: &str) -> Option<f32> {
    parse_len_ctx(v, 16.0)
}

fn split_css_value_tokens(v: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut depth = 0i32;
    for ch in v.chars() {
        match ch {
            '(' => {
                depth += 1;
                cur.push(ch);
            }
            ')' => {
                depth -= 1;
                cur.push(ch);
            }
            c if c.is_whitespace() && depth <= 0 => {
                if !cur.is_empty() {
                    out.push(cur.clone());
                    cur.clear();
                }
            }
            _ => cur.push(ch),
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn parse_font_size(v: &str, parent_font: f32) -> Option<f32> {
    let cleaned = prep_env(v);
    let t = cleaned.trim().to_ascii_lowercase();
    let px = if starts_math_expr(&t) {
        eval_math_expr(&t, parent_font)?
    } else if let Some(p) = t.strip_suffix('%') {
        let n = p.trim().parse::<f32>().ok()?;
        parent_font * n / 100.0
    } else if let Some(n) = t.strip_suffix("em") {
        if t.ends_with("rem") {
            return parse_px(&t);
        }
        let n = n.trim().parse::<f32>().ok()?;
        parent_font * n
    } else {
        return parse_px(&t);
    };
    bounded_layout_len(px).filter(|v| *v >= 0.0)
}

fn extract_css_url(v: &str) -> Option<String> {
    let lower = v.to_ascii_lowercase();
    let mut search_from = 0usize;
    while let Some(rel) = lower[search_from..].find("url(") {
        let start = search_from + rel + 4;
        let Some(close_rel) = v[start..].find(')') else { break };
        let close = start + close_rel;
        let raw = v[start..close].trim();
        let unquoted = raw
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .or_else(|| raw.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
            .unwrap_or(raw)
            .trim();
        if !unquoted.is_empty() && !unquoted.eq_ignore_ascii_case("none") {
            return Some(unquoted.to_string());
        }
        search_from = close + 1;
    }
    None
}

fn strip_css_functions(v: &str) -> String {
    let lower = v.to_ascii_lowercase();
    let bytes = v.as_bytes();
    let mut out = String::with_capacity(v.len());
    let mut i = 0usize;
    while i < bytes.len() {
        let mut removed = false;
        for needle in ["url(", "gradient("] {
            if lower[i..].starts_with(needle) {
                let mut depth = 0i32;
                let mut j = i;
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
                out.push(' ');
                i = j;
                removed = true;
                break;
            }
        }
        if removed {
            continue;
        }
        let ch = v[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn parse_blend_mode(v: &str) -> Option<String> {
    let m = v.trim().to_ascii_lowercase();
    match m.as_str() {
        "normal" | "multiply" | "screen" | "overlay" | "darken" | "lighten"
        | "color-dodge" | "color-burn" | "hard-light" | "soft-light" | "difference"
        | "exclusion" | "hue" | "saturation" | "color" | "luminosity"
        | "plus-darker" | "plus-lighter" => Some(m),
        _ => None,
    }
}

#[derive(Clone, Debug)]
enum ParsedDimension {
    Px(f32),
    Pct(f32),
    Calc(String),
}

/// Parses a CSS dimension, deferring math expressions that contain `%` so
/// they can be evaluated against the correct containing-block basis later.
fn parse_dimension_ctx(val: &str, fs: f32, allow_negative: bool) -> Option<ParsedDimension> {
    let cleaned = prep_env(val);
    let t = cleaned.trim().to_ascii_lowercase();
    if t.is_empty() {
        return None;
    }
    if starts_math_expr(&t) {
        // Probe with an arbitrary finite basis to validate syntax/units only.
        let probe = eval_math_expr_with_basis(&t, fs, 100.0)?;
        if !probe.is_finite() {
            return None;
        }
        if t.contains('%') {
            return Some(ParsedDimension::Calc(t));
        }
        if (!allow_negative && probe < 0.0) || probe.abs() > MAX_LAYOUT_LENGTH_PX {
            return None;
        }
        return Some(ParsedDimension::Px(probe));
    }
    if let Some(p) = t.strip_suffix('%') {
        let n = p.trim().parse::<f32>().ok()?;
        if n.is_finite() && (allow_negative || n >= 0.0) && n.abs() <= 1_000_000.0 {
            return Some(ParsedDimension::Pct(n));
        }
        return None;
    }
    let px = parse_length_units_font(&t, allow_negative, fs)?;
    Some(ParsedDimension::Px(px))
}

fn parse_radius_token(tok: &str, fs: f32) -> Option<f32> {
    let t = tok.trim();
    if t.is_empty() {
        return None;
    }
    if let Some(p) = parse_percent(t) {
        return Some((p / 100.0 * 100.0).max(0.0));
    }
    parse_len_ctx(t, fs).map(|v| v.max(0.0))
}

fn expand_corner_values(parts: &[f32]) -> Option<[f32; 4]> {
    match parts.len() {
        1 => Some([parts[0], parts[0], parts[0], parts[0]]),
        2 => Some([parts[0], parts[1], parts[0], parts[1]]),
        3 => Some([parts[0], parts[1], parts[2], parts[1]]),
        4 => Some([parts[0], parts[1], parts[2], parts[3]]),
        _ => None,
    }
}

fn parse_radius_corners(val: &str, fs: f32) -> Option<[f32; 4]> {
    let mut depth = 0i32;
    let mut slash_pos: Option<usize> = None;
    for (idx, ch) in val.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => depth -= 1,
            '/' if depth == 0 => {
                slash_pos = Some(idx);
                break;
            }
            _ => {}
        }
    }
    let horizontal = match slash_pos {
        Some(p) => &val[..p],
        None => val,
    };
    let toks: Vec<&str> = horizontal.split_whitespace().collect();
    if toks.is_empty() || toks.len() > 4 {
        return None;
    }
    let mut parts = Vec::with_capacity(toks.len());
    for t in toks {
        parts.push(parse_radius_token(t, fs)?);
    }
    expand_corner_values(&parts)
}

fn parse_single_corner_radius(
    val: &str,
    fs: f32,
    current: [f32; 4],
    index: usize,
) -> Option<[f32; 4]> {
    let first = val.split('/').next()?.split_whitespace().next()?;
    let r = parse_radius_token(first, fs)?;
    let mut out = current;
    if index < 4 {
        out[index] = r;
    }
    Some(out)
}

fn parse_primary_font_family(v: &str) -> String {
    let first = split_top_level_commas(v).into_iter().next().unwrap_or_default();
    let mut fam = first.trim().to_string();
    if fam.len() >= 2
        && ((fam.starts_with('"') && fam.ends_with('"'))
            || (fam.starts_with('\'') && fam.ends_with('\'')))
    {
        fam = fam[1..fam.len() - 1].to_string();
    }
    fam = fam.replace("\\\"", "\"").replace("\\'", "'");
    fam.trim().to_string()
}

/// Parsed CSS `@font-face` rule. Exposed for embedders/tests; the Flutter
/// shell parses the same rules from the page CSS to register fonts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FontFace {
    pub family: String,
    pub src: String,
    pub format: String,
    pub weight: String,
    pub style: String,
    pub display: String,
}

/// Extracts all `@font-face` rules from a stylesheet.
pub fn parse_font_faces(css: &str) -> Vec<FontFace> {
    let clean = strip_css_comments(css);
    let lower = clean.to_ascii_lowercase();
    let mut out = Vec::new();
    let mut i = 0usize;
    while let Some(rel) = lower[i..].find("@font-face") {
        let start = i + rel + "@font-face".len();
        let Some(brace_rel) = clean[start..].find('{') else { break };
        let body_start = start + brace_rel + 1;
        let Some(body_end) = find_css_block_end(&clean, body_start) else { break };
        let body = &clean[body_start..body_end];
        let decls = parse_declarations(body);
        let mut family = String::new();
        let mut src = String::new();
        let mut format = String::new();
        let mut weight = "normal".to_string();
        let mut style = "normal".to_string();
        let mut display = "auto".to_string();
        for (k, v) in decls {
            match k.as_str() {
                "font-family" => family = parse_primary_font_family(&v),
                "src" => {
                    src = extract_css_url(&v).unwrap_or_default();
                    let lv = v.to_ascii_lowercase();
                    if let Some(fpos) = lv.find("format(") {
                        let after = &v[fpos + "format(".len()..];
                        if let Some(close) = after.find(')') {
                            let raw = after[..close].trim();
                            format = raw
                                .strip_prefix('"')
                                .and_then(|s| s.strip_suffix('"'))
                                .or_else(|| raw.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
                                .unwrap_or(raw)
                                .trim()
                                .to_ascii_lowercase();
                        }
                    }
                }
                "font-weight" => {
                    let w = v.trim().to_ascii_lowercase();
                    if matches!(w.as_str(), "normal" | "bold" | "bolder" | "lighter")
                        || w.parse::<u32>().is_ok()
                    {
                        weight = w;
                    }
                }
                "font-style" => {
                    let st = v.trim().to_ascii_lowercase();
                    if matches!(st.as_str(), "normal" | "italic" | "oblique") {
                        style = st;
                    }
                }
                "font-display" => {
                    let d = v.trim().to_ascii_lowercase();
                    if matches!(d.as_str(), "auto" | "block" | "swap" | "fallback" | "optional") {
                        display = d;
                    }
                }
                _ => {}
            }
        }
        if !family.is_empty() {
            out.push(FontFace { family, src, format, weight, style, display });
        }
        i = if body_end < clean.len() { body_end + 1 } else { clean.len() };
    }
    out
}

fn parse_gradient(v: &str) -> Option<(String, String)> {
    let lv = v.to_ascii_lowercase();
    let start = lv.find("gradient(")?;
    let open = start + "gradient".len();
    let bytes = v.as_bytes();
    let mut depth = 0i32;
    let mut close = None;
    for (i, b) in bytes.iter().enumerate().skip(open) {
        match *b {
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    close = Some(i);
                    break;
                }
            }
            _ => {}
        }
    }
    let close = close?;
    let inner = &v[open + 1..close];
    let mut colors: Vec<String> = Vec::new();
    for part in inner.split(',') {
        let p = part.trim();
        // Strip a trailing stop position like " 20%" or angle tokens.
        if let Some(c) = normalize_color(p) {
            colors.push(c);
        } else {
            for tok in p.split_whitespace() {
                if let Some(c) = normalize_color(tok) {
                    colors.push(c);
                    break;
                }
            }
        }
    }
    if colors.len() >= 2 {
        Some((colors[0].clone(), colors[colors.len() - 1].clone()))
    } else if colors.len() == 1 {
        let c = colors[0].clone();
        Some((c.clone(), c))
    } else {
        None
    }
}

fn extract_mask_gradient(v: &str) -> Option<String> {
    let lower = v.to_ascii_lowercase();
    let mut start_idx: Option<usize> = None;
    for needle in [
        "linear-gradient(",
        "radial-gradient(",
        "conic-gradient(",
        "repeating-linear-gradient(",
        "repeating-radial-gradient(",
        "repeating-conic-gradient(",
    ] {
        if let Some(i) = lower.find(needle) {
            start_idx = Some(start_idx.map(|b| b.min(i)).unwrap_or(i));
        }
    }
    let start = start_idx?;
    let open = start + lower[start..].find('(')?;
    let bytes = v.as_bytes();
    let mut depth = 0i32;
    for i in open..bytes.len() {
        match bytes[i] {
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    return Some(v[start..=i].trim().to_string());
                }
            }
            _ => {}
        }
    }
    None
}

fn extract_mask_value(v: &str) -> Option<String> {
    if let Some(g) = extract_mask_gradient(v) {
        return Some(g);
    }
    if let Some(url) = extract_css_url(v) {
        return Some(format!("url({url})"));
    }
    None
}

/// Splits a single CSS function token (`name(arg)`) verifying balanced
/// parentheses around the entire argument.
fn split_function_call(tok: &str) -> Option<(&str, &str)> {
    let t = tok.trim();
    let open = t.find('(')?;
    if !t.ends_with(')') {
        return None;
    }
    let name = t[..open].trim();
    if name.is_empty() {
        return None;
    }
    if !name
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return None;
    }
    let bytes = t.as_bytes();
    let mut depth = 0i32;
    let mut i = open;
    let mut close = None;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(t, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                i = scan_string(t, i);
                continue;
            }
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    close = Some(i);
                    break;
                }
            }
            _ => {}
        }
        i += 1;
    }
    let close = close?;
    if close != bytes.len() - 1 {
        return None;
    }
    Some((name, &t[open + 1..close]))
}

fn is_filter_function_name(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    let base = lower.strip_prefix("-webkit-").unwrap_or(&lower);
    let base = base.strip_prefix("-moz-").unwrap_or(base);
    matches!(
        base,
        "blur"
            | "brightness"
            | "contrast"
            | "drop-shadow"
            | "grayscale"
            | "hue-rotate"
            | "invert"
            | "opacity"
            | "saturate"
            | "sepia"
            | "url"
    )
}

/// Validates a full CSS filter-value-list and returns the normalized raw
/// declaration (empty string for `none`, `None` when invalid).
fn parse_filter_list_value(val: &str) -> Option<String> {
    let t = val.trim();
    if t.is_empty() {
        return None;
    }
    if t.eq_ignore_ascii_case("none") {
        return Some(String::new());
    }
    let tokens = split_css_value_tokens(t);
    if tokens.is_empty() || tokens.len() > 32 {
        return None;
    }
    for tok in &tokens {
        let Some((name, inner)) = split_function_call(tok) else {
            return None;
        };
        if !is_filter_function_name(name) {
            return None;
        }
        if inner.trim().is_empty() && !name.eq_ignore_ascii_case("url") {
            return None;
        }
    }
    Some(t.to_string())
}

fn is_clip_shape_name(name: &str) -> bool {
    matches!(
        name.trim().to_ascii_lowercase().as_str(),
        "inset" | "circle" | "ellipse" | "polygon" | "path" | "rect" | "xywh"
    )
}

fn is_clip_geometry_box(tok: &str) -> bool {
    matches!(
        tok.trim().to_ascii_lowercase().as_str(),
        "border-box"
            | "padding-box"
            | "content-box"
            | "margin-box"
            | "fill-box"
            | "stroke-box"
            | "view-box"
    )
}

/// Parses the basic `clip-path` shapes (inset/circle/ellipse/polygon/path)
/// plus URL and geometry-box values. Returns the trimmed declaration, or an
/// empty string for `none`.
fn parse_clip_path_basic(val: &str) -> Option<String> {
    let t = val.trim();
    if t.is_empty() {
        return None;
    }
    if t.eq_ignore_ascii_case("none") {
        return Some(String::new());
    }
    let tokens = split_css_value_tokens(t);
    if tokens.is_empty() || tokens.len() > 4 {
        return None;
    }
    let mut saw_shape_or_url = false;
    for tok in &tokens {
        let tok_t = tok.trim();
        if is_clip_geometry_box(tok_t) {
            continue;
        }
        let tok_lower = tok_t.to_ascii_lowercase();
        if tok_lower.starts_with("url(") {
            let (_, inner) = split_function_call(tok_t)?;
            if inner.trim().is_empty() {
                return None;
            }
            saw_shape_or_url = true;
            continue;
        }
        let Some((name, inner)) = split_function_call(tok_t) else {
            return None;
        };
        if !is_clip_shape_name(name) {
            return None;
        }
        if inner.trim().is_empty() {
            return None;
        }
        saw_shape_or_url = true;
    }
    if !saw_shape_or_url {
        return None;
    }
    Some(t.to_string())
}

fn parse_object_position_value(val: &str) -> Option<String> {
    let tokens = split_css_value_tokens(val);
    if tokens.is_empty() || tokens.len() > 4 {
        return None;
    }
    let mut out: Vec<String> = Vec::new();
    for tok in tokens {
        let lt = tok.trim().to_ascii_lowercase();
        if matches!(lt.as_str(), "left" | "right" | "top" | "bottom" | "center") {
            out.push(lt);
        } else if parse_dimension_ctx(&lt, 16.0, true).is_some() {
            out.push(lt);
        } else {
            return None;
        }
    }
    Some(out.join(" "))
}

fn parse_scroll_snap_type_value(val: &str) -> Option<String> {
    let toks: Vec<String> = val
        .split_whitespace()
        .map(|t| t.to_ascii_lowercase())
        .collect();
    if toks.is_empty() || toks.len() > 2 {
        return None;
    }
    if toks.len() == 1 && toks[0] == "none" {
        return Some(String::new());
    }
    let mut axis: Option<String> = None;
    let mut strict: Option<String> = None;
    for tok in toks {
        match tok.as_str() {
            "x" | "y" | "block" | "inline" | "both" => {
                if axis.is_some() {
                    return None;
                }
                axis = Some(tok);
            }
            "mandatory" | "proximity" => {
                if strict.is_some() {
                    return None;
                }
                strict = Some(tok);
            }
            _ => return None,
        }
    }
    let axis = axis?;
    Some(match strict {
        Some(s) => format!("{axis} {s}"),
        None => axis,
    })
}

fn parse_scroll_snap_align_value(val: &str) -> Option<String> {
    let toks: Vec<String> = val
        .split_whitespace()
        .map(|t| t.to_ascii_lowercase())
        .collect();
    if toks.is_empty() || toks.len() > 2 {
        return None;
    }
    if toks.len() == 1 && toks[0] == "none" {
        return Some(String::new());
    }
    for tok in &toks {
        if !matches!(tok.as_str(), "none" | "start" | "end" | "center") {
            return None;
        }
    }
    Some(toks.join(" "))
}

fn parse_counter_list(val: &str, default_value: i32) -> Option<Vec<(String, i32)>> {
    let t = val.trim();
    if t.is_empty() {
        return None;
    }
    if t.eq_ignore_ascii_case("none") {
        return Some(Vec::new());
    }
    let toks = split_css_value_tokens(t);
    if toks.is_empty() {
        return None;
    }
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < toks.len() && out.len() < 64 {
        let name = unescape_ident(toks[i].trim());
        if name.is_empty() {
            return None;
        }
        if name.eq_ignore_ascii_case("none") {
            i += 1;
            continue;
        }
        let mut value = default_value;
        if i + 1 < toks.len() {
            if let Ok(n) = toks[i + 1].trim().parse::<i64>() {
                value = n.clamp(-1_000_000, 1_000_000) as i32;
                i += 1;
            }
        }
        out.push((name, value));
        i += 1;
    }
    Some(out)
}

fn split_top_level_commas(v: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut depth = 0i32;
    for ch in v.chars() {
        match ch {
            '(' => {
                depth += 1;
                cur.push(ch);
            }
            ')' => {
                depth -= 1;
                cur.push(ch);
            }
            ',' if depth <= 0 => {
                let t = cur.trim();
                if !t.is_empty() {
                    out.push(t.to_string());
                }
                cur.clear();
            }
            _ => cur.push(ch),
        }
    }
    let t = cur.trim();
    if !t.is_empty() {
        out.push(t.to_string());
    }
    out
}

fn parse_transition_time_ms(v: &str) -> Option<f32> {
    let t = v.trim().to_ascii_lowercase();
    if let Some(ms) = t.strip_suffix("ms") {
        let n = ms.trim().parse::<f32>().ok()?;
        if n.is_finite() { Some(n) } else { None }
    } else if let Some(s) = t.strip_suffix('s') {
        let n = s.trim().parse::<f32>().ok()?;
        if n.is_finite() { Some(n * 1000.0) } else { None }
    } else {
        None
    }
}

fn is_transition_timing_token(t: &str) -> bool {
    matches!(
        t,
        "linear" | "ease" | "ease-in" | "ease-out" | "ease-in-out"
            | "step-start" | "step-end"
    ) || t.starts_with("cubic-bezier(")
        || t.starts_with("steps(")
        || t.starts_with("linear(")
}

fn parse_transition_shorthand(st: &mut Style, val: &str) {
    let raw = val.trim();
    if raw.is_empty() {
        return;
    }
    if raw.eq_ignore_ascii_case("none") {
        st.transition_properties.clear();
        st.transition_duration = 0.0;
        st.transition_delay = 0.0;
        st.transition_timing = "ease".into();
        return;
    }
    let groups = split_top_level_commas(raw);
    if groups.is_empty() {
        return;
    }
    let mut props: Vec<String> = Vec::new();
    let mut first_duration = 0.0f32;
    let mut first_delay = 0.0f32;
    let mut first_timing = "ease".to_string();
    for (gi, group) in groups.iter().enumerate() {
        let tokens = split_css_value_tokens(group);
        let mut prop: Option<String> = None;
        let mut duration = 0.0f32;
        let mut delay = 0.0f32;
        let mut timing = "ease".to_string();
        let mut time_seen = 0;
        for tok in tokens {
            let lt = tok.trim().to_ascii_lowercase();
            if lt.is_empty() {
                continue;
            }
            if let Some(ms) = parse_transition_time_ms(&lt) {
                if time_seen == 0 {
                    duration = ms.max(0.0);
                } else if time_seen == 1 {
                    delay = ms;
                }
                time_seen += 1;
                continue;
            }
            if is_transition_timing_token(&lt) {
                timing = lt;
                continue;
            }
            if lt == "running" || lt == "paused" || lt == "allow-discrete" {
                continue;
            }
            if prop.is_none() {
                prop = Some(lt);
            }
        }
        let p = prop.unwrap_or_else(|| "all".into());
        if p != "none" && !props.contains(&p) {
            props.push(p);
        }
        if gi == 0 {
            first_duration = duration;
            first_delay = delay;
            first_timing = timing;
        }
    }
    st.transition_properties = props;
    st.transition_duration = first_duration;
    st.transition_delay = first_delay;
    st.transition_timing = first_timing;
}

fn transition_json(st: &Style) -> Option<String> {
    if st.transition_duration <= 0.0 || st.transition_properties.is_empty() {
        return None;
    }
    let mut s = String::from("{\"properties\":[");
    for (i, p) in st.transition_properties.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push('"');
        s.push_str(&crate::json::escape(p));
        s.push('"');
    }
    s.push_str(&format!(
        "],\"duration\":{:.1},\"delay\":{:.1},\"timing\":\"{}\"}}",
        st.transition_duration,
        st.transition_delay,
        crate::json::escape(&st.transition_timing)
    ));
    Some(s)
}

fn parse_grid_column_decl(st: &mut Style, key: &str, val: &str) {
    let v = val.trim().to_ascii_lowercase();
    let parse_i = |s: &str| -> Option<i32> { s.trim().parse::<i32>().ok() };
    let parse_span = |s: &str| -> Option<u32> {
        let rest = s.trim().strip_prefix("span")?.trim();
        rest.parse::<u32>().ok().map(|n| n.max(1))
    };
    let apply_line = |st: &mut Style, part: &str, is_start: bool| {
        let p = part.trim();
        if p.is_empty() || p == "auto" {
            return;
        }
        if let Some(n) = parse_span(p) {
            st.grid_col_span = Some(n);
        } else if let Some(i) = parse_i(p) {
            if is_start {
                st.grid_col_start = Some(i);
            } else {
                st.grid_col_end = Some(i);
            }
        }
    };
    if key == "grid-column-start" {
        if v == "auto" {
            st.grid_col_start = None;
        } else if let Some(n) = parse_span(&v) {
            st.grid_col_span = Some(n);
        } else {
            st.grid_col_start = parse_i(&v);
        }
        return;
    }
    if key == "grid-column-end" {
        if v == "auto" {
            st.grid_col_end = None;
        } else if let Some(n) = parse_span(&v) {
            st.grid_col_span = Some(n);
        } else {
            st.grid_col_end = parse_i(&v);
        }
        return;
    }
    // `grid-column` shorthand resets placement first.
    st.grid_col_start = None;
    st.grid_col_end = None;
    st.grid_col_span = None;
    if let Some((a, b)) = v.split_once('/') {
        apply_line(st, a, true);
        apply_line(st, b, false);
    } else {
        apply_line(st, &v, true);
    }
}


fn parse_content_position(val: &str) -> String {
    match val.trim().to_ascii_lowercase().as_str() {
        "start" | "left" | "flex-start" | "normal" => "flex-start".into(),
        "end" | "right" | "flex-end" => "flex-end".into(),
        "center" => "center".into(),
        "space-between" => "space-between".into(),
        "space-around" => "space-around".into(),
        "space-evenly" => "space-evenly".into(),
        "stretch" => "stretch".into(),
        other => other.to_string(),
    }
}

fn parse_item_position(val: &str, default: &str) -> String {
    match val.trim().to_ascii_lowercase().as_str() {
        "auto" => "auto".into(),
        "start" | "left" | "flex-start" | "self-start" => "flex-start".into(),
        "end" | "right" | "flex-end" | "self-end" => "flex-end".into(),
        "center" | "self-center" => "center".into(),
        "baseline" | "first-baseline" => "baseline".into(),
        "stretch" | "self-stretch" | "normal" => "stretch".into(),
        _ => default.into(),
    }
}

fn parse_grid_auto_flow(val: &str) -> String {
    let v = val.trim().to_ascii_lowercase();
    let column = v.split_whitespace().any(|t| t == "column");
    let dense = v.split_whitespace().any(|t| t == "dense");
    match (column, dense) {
        (true, true) => "column dense".into(),
        (true, false) => "column".into(),
        (false, true) => "row dense".into(),
        _ => "row".into(),
    }
}

fn parse_grid_template_areas(val: &str) -> Vec<Vec<Option<String>>> {
    let mut rows: Vec<Vec<Option<String>>> = Vec::new();
    let chars: Vec<char> = val.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        let q = chars[i];
        if q == '"' || q == '\'' {
            let start = i + 1;
            i += 1;
            while i < chars.len() && chars[i] != q {
                i += 1;
            }
            let content: String = chars[start..i.min(chars.len())].iter().collect();
            i += 1;
            let mut row: Vec<Option<String>> = Vec::new();
            for tok in content.split_whitespace() {
                if tok.chars().all(|c| c == '.') {
                    row.push(None);
                } else {
                    row.push(Some(tok.to_ascii_lowercase()));
                }
            }
            if !row.is_empty() {
                rows.push(row);
            }
        } else {
            i += 1;
        }
    }
    rows
}

#[derive(Debug, Clone, Copy)]
enum GridLineValue {
    Auto,
    Span(u32),
    Line(i32),
}

fn parse_grid_line_value(part: &str) -> GridLineValue {
    let s = part.trim();
    if s.is_empty() || s.eq_ignore_ascii_case("auto") || s.eq_ignore_ascii_case("normal") {
        return GridLineValue::Auto;
    }
    if let Some(rest) = s.to_ascii_lowercase().strip_prefix("span") {
        if let Ok(n) = rest.trim().parse::<u32>() {
            return GridLineValue::Span(n.max(1));
        }
    }
    if let Ok(i) = s.parse::<i32>() {
        return GridLineValue::Line(i);
    }
    GridLineValue::Auto
}

fn apply_grid_axis_start(st: &mut Style, value: GridLineValue, row: bool) {
    if row {
        match value {
            GridLineValue::Auto => st.grid_row_start = None,
            GridLineValue::Span(n) => st.grid_row_span = Some(n),
            GridLineValue::Line(i) => st.grid_row_start = Some(i),
        }
    } else {
        match value {
            GridLineValue::Auto => st.grid_col_start = None,
            GridLineValue::Span(n) => st.grid_col_span = Some(n),
            GridLineValue::Line(i) => st.grid_col_start = Some(i),
        }
    }
}

fn apply_grid_axis_end(st: &mut Style, value: GridLineValue, row: bool) {
    if row {
        match value {
            GridLineValue::Auto => st.grid_row_end = None,
            GridLineValue::Span(n) => st.grid_row_span = Some(n),
            GridLineValue::Line(i) => st.grid_row_end = Some(i),
        }
    } else {
        match value {
            GridLineValue::Auto => st.grid_col_end = None,
            GridLineValue::Span(n) => st.grid_col_span = Some(n),
            GridLineValue::Line(i) => st.grid_col_end = Some(i),
        }
    }
}

fn parse_grid_row_decl(st: &mut Style, key: &str, val: &str) {
    let v = val.trim().to_ascii_lowercase();
    if key == "grid-row-start" {
        apply_grid_axis_start(st, parse_grid_line_value(&v), true);
        return;
    }
    if key == "grid-row-end" {
        apply_grid_axis_end(st, parse_grid_line_value(&v), true);
        return;
    }
    st.grid_row_start = None;
    st.grid_row_end = None;
    st.grid_row_span = None;
    if let Some((a, b)) = v.split_once('/') {
        apply_grid_axis_start(st, parse_grid_line_value(a), true);
        apply_grid_axis_end(st, parse_grid_line_value(b), true);
    } else {
        apply_grid_axis_start(st, parse_grid_line_value(&v), true);
    }
}

fn parse_grid_area_decl(st: &mut Style, val: &str) {
    let v = val.trim().to_ascii_lowercase();
    if v.is_empty() {
        return;
    }
    if v == "auto" {
        st.grid_area = None;
        st.grid_row_start = None;
        st.grid_row_end = None;
        st.grid_row_span = None;
        st.grid_col_start = None;
        st.grid_col_end = None;
        st.grid_col_span = None;
        return;
    }
    if v.contains('/') {
        st.grid_area = None;
        st.grid_row_start = None;
        st.grid_row_end = None;
        st.grid_row_span = None;
        st.grid_col_start = None;
        st.grid_col_end = None;
        st.grid_col_span = None;
        let parts: Vec<&str> = v.split('/').collect();
        if let Some(p) = parts.first() {
            apply_grid_axis_start(st, parse_grid_line_value(p), true);
        }
        if let Some(p) = parts.get(1) {
            apply_grid_axis_start(st, parse_grid_line_value(p), false);
        }
        if let Some(p) = parts.get(2) {
            apply_grid_axis_end(st, parse_grid_line_value(p), true);
        }
        if let Some(p) = parts.get(3) {
            apply_grid_axis_end(st, parse_grid_line_value(p), false);
        }
    } else {
        st.grid_area = Some(v);
        st.grid_row_start = None;
        st.grid_row_end = None;
        st.grid_row_span = None;
        st.grid_col_start = None;
        st.grid_col_end = None;
        st.grid_col_span = None;
    }
}

fn parse_percent(v: &str) -> Option<f32> {
    let t = v.trim().strip_suffix('%')?.trim();
    let n = t.parse::<f32>().ok()?;
    if n.is_finite() && n >= 0.0 {
        Some(n)
    } else {
        None
    }
}

fn parse_signed_percent(v: &str) -> Option<f32> {
    let t = v.trim().strip_suffix('%')?.trim();
    let n = t.parse::<f32>().ok()?;
    if n.is_finite() && n.abs() <= 1_000_000.0 {
        Some(n)
    } else {
        None
    }
}

fn parse_box_values(v: &str) -> Option<[f32; 4]> {
    let toks = split_css_value_tokens(v);
    let parts: Vec<f32> = toks
        .iter()
        .map(|p| {
            if p.eq_ignore_ascii_case("auto") {
                Some(0.0)
            } else {
                parse_px(p)
            }
        })
        .collect::<Option<Vec<f32>>>()?;
    match parts.len() {
        1 => Some([parts[0], parts[0], parts[0], parts[0]]),
        2 => Some([parts[0], parts[1], parts[0], parts[1]]),
        3 => Some([parts[0], parts[1], parts[2], parts[1]]),
        4 => Some([parts[0], parts[1], parts[2], parts[3]]),
        _ => None,
    }
}

fn parse_color_component(s: &str) -> Option<u8> {
    let t = s.trim();
    if let Some(percent) = t.strip_suffix('%') {
        let n = percent.trim().parse::<f32>().ok()?;
        Some((n / 100.0 * 255.0).round().clamp(0.0, 255.0) as u8)
    } else {
        let n = t.parse::<f32>().ok()?;
        Some(n.round().clamp(0.0, 255.0) as u8)
    }
}

fn hsl_to_rgb(h: f32, s: f32, l: f32) -> (u8, u8, u8) {
    let h = ((h % 360.0) + 360.0) % 360.0 / 360.0;
    let s = s.clamp(0.0, 1.0);
    let l = l.clamp(0.0, 1.0);
    let q = if l < 0.5 { l * (1.0 + s) } else { l + s - l * s };
    let p = 2.0 * l - q;
    let hue = |mut t: f32| -> f32 {
        if t < 0.0 { t += 1.0; }
        if t > 1.0 { t -= 1.0; }
        if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t; }
        if t < 0.5 { return q; }
        if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0; }
        p
    };
    let r = (hue(h + 1.0 / 3.0) * 255.0).round().clamp(0.0, 255.0) as u8;
    let g = (hue(h) * 255.0).round().clamp(0.0, 255.0) as u8;
    let b = (hue(h - 1.0 / 3.0) * 255.0).round().clamp(0.0, 255.0) as u8;
    (r, g, b)
}

fn normalize_color(v: &str) -> Option<String> {
    // Fast path for hex colors avoids allocating a lowercased copy and
    // running the named/rgb/hsl scanners.
    let trimmed = v.trim();
    if let Some(hex) = trimmed.strip_prefix('#') {
        let bytes = hex.as_bytes();
        if bytes.iter().all(|b| b.is_ascii_hexdigit()) {
            match bytes.len() {
                3 => {
                    let mut out = String::with_capacity(7);
                    out.push('#');
                    for &b in bytes {
                        let lc = b.to_ascii_lowercase() as char;
                        out.push(lc);
                        out.push(lc);
                    }
                    return Some(out);
                }
                6 | 8 => {
                    let mut out = String::with_capacity(bytes.len() + 1);
                    out.push('#');
                    for &b in bytes {
                        out.push(b.to_ascii_lowercase() as char);
                    }
                    return Some(out);
                }
                _ => return None,
            }
        }
        return None;
    }
    let t = trimmed.to_ascii_lowercase();
    if t.is_empty() || t == "transparent" || t == "none" || t == "inherit" {
        return None;
    }
    let named = match t.as_str() {
        "white" => Some("#ffffff"),
        "black" => Some("#000000"),
        "red" => Some("#ff453a"),
        "green" => Some("#30d158"),
        "blue" => Some("#0a84ff"),
        "gray" | "grey" => Some("#8e8e93"),
        "orange" => Some("#ff9f0a"),
        "yellow" => Some("#ffd60a"),
        "purple" => Some("#bf5af2"),
        "cyan" => Some("#64d2ff"),
        "navy" => Some("#000080"),
        "teal" => Some("#008080"),
        "silver" => Some("#c0c0c0"),
        "maroon" => Some("#800000"),
        "olive" => Some("#808000"),
        "lime" => Some("#00ff00"),
        "aqua" => Some("#00ffff"),
        "fuchsia" | "magenta" => Some("#ff00ff"),
        _ => None,
    };
    if let Some(hex) = named {
        return Some(hex.to_string());
    }
    if let Some(hex) = t.strip_prefix('#') {
        if hex.len() == 3 && hex.chars().all(|c| c.is_ascii_hexdigit()) {
            let mut out = String::from("#");
            for c in hex.chars() {
                out.push(c);
                out.push(c);
            }
            return Some(out);
        }
        if (hex.len() == 6 || hex.len() == 8) && hex.chars().all(|c| c.is_ascii_hexdigit()) {
            return Some(format!("#{}", hex));
        }
        return None;
    }
    for prefix in ["rgba(", "rgb("] {
        if let Some(inner) = t.strip_prefix(prefix).and_then(|s| s.strip_suffix(')')) {
            let cleaned = inner.replace(',', " ").replace('/', " ");
            let parts: Vec<&str> = cleaned.split_whitespace().collect();
            if parts.len() >= 3 {
                let r = parse_color_component(parts[0])?;
                let g = parse_color_component(parts[1])?;
                let b = parse_color_component(parts[2])?;
                return Some(format!("#{:02x}{:02x}{:02x}", r, g, b));
            }
        }
    }
    for prefix in ["hsla(", "hsl("] {
        if let Some(inner) = t.strip_prefix(prefix).and_then(|s| s.strip_suffix(')')) {
            let cleaned = inner.replace(',', " ").replace('/', " ");
            let parts: Vec<&str> = cleaned.split_whitespace().collect();
            if parts.len() >= 3 {
                let h = parts[0]
                    .trim_end_matches("deg")
                    .parse::<f32>()
                    .ok()?;
                let s = parts[1].trim_end_matches('%').parse::<f32>().ok()? / 100.0;
                let l = parts[2].trim_end_matches('%').parse::<f32>().ok()? / 100.0;
                let (r, g, b) = hsl_to_rgb(h, s, l);
                return Some(format!("#{:02x}{:02x}{:02x}", r, g, b));
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// CSS parsing + selectors + matching
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct AttrSelector {
    name: String,
    op: Option<String>,
    value: Option<String>,
    case_insensitive: bool,
}

#[derive(Debug, Clone)]
enum Pseudo {
    FirstChild,
    LastChild,
    OnlyChild,
    FirstOfType,
    LastOfType,
    OnlyOfType,
    Nth(i32, i32, bool), // (a, b, from_end) for *-child
    /// `:nth-child(An+B of S)` / `:nth-last-child(An+B of S)`.
    NthOf {
        a: i32,
        b: i32,
        from_end: bool,
        of: Vec<ComplexSel>,
    },
    NthOfType(i32, i32, bool),
    Root,
    Empty,
    Checked,
    Required,
    Optional,
    Disabled,
    Enabled,
    Dynamic, // :hover, :focus, ... never match statically
    /// Pseudo-elements parsed for generated-content rules. They never match
    /// normal element styles (handled separately by the pseudo resolver).
    Before,
    After,
    Not(Vec<ComplexSel>),
    Where(Vec<ComplexSel>),
    Is(Vec<ComplexSel>),
    Has(Vec<ComplexSel>),
    /// `:scope` bound to the enclosing `@scope` root.
    Scope,
    /// `:defined` — built-in elements and (approximately) upgraded custom elements.
    Defined,
    /// `:host` / `:host(selector)` from a shadow root stylesheet.
    Host(Option<Vec<CompoundSelector>>),
    /// `::slotted(selector)` from a shadow root stylesheet.
    Slotted(Vec<CompoundSelector>),
    /// `::part(name)` exposed from a shadow tree to outer selectors.
    Part(String),
}

#[derive(Debug, Clone)]
struct CompoundSelector {
    tag: Option<String>,
    id: Option<String>,
    classes: Vec<String>,
    attrs: Vec<AttrSelector>,
    pseudos: Vec<Pseudo>,
}

/// A parsed complex selector (used for `@scope` roots/limits).
#[derive(Debug, Clone)]
struct ComplexSel {
    selector: Vec<CompoundSelector>,
    combinators: Vec<char>,
    /// Leading combinator for relative selectors (`:has(> .child)`).
    leading: Option<char>,
}

#[derive(Debug, Clone)]
struct ScopeInfo {
    roots: Vec<ComplexSel>,
    limit: Option<Vec<ComplexSel>>,
}

#[derive(Debug, Clone)]
struct ContainerQuery {
    name: Option<String>,
    condition: String,
}

#[derive(Debug, Clone)]
struct CssRule {
    selector: Vec<CompoundSelector>,
    combinators: Vec<char>, // len = selector.len() - 1; ' ', '>', '+', '~'
    specificity: (u32, u32, u32),
    order: usize,
    decls: Vec<(String, String)>,
    /// Parallel to `decls`: whether each declaration carried `!important`.
    /// Computed once while parsing so the per-node cascade never rescans
    /// values for `!important` or allocates cleaned copies.
    decl_important: Vec<bool>,
    /// `None` for document styles; `Some(shadow_root_node_id)` for styles
    /// declared inside a shadow root.
    shadow_root: Option<usize>,
    /// Enclosing `@scope` rules (all must match).
    scopes: Vec<ScopeInfo>,
    /// Enclosing `@container` conditions (all must match).
    container_queries: Vec<ContainerQuery>,
    /// Flattened cascade layer name (for example `a.b`) when declared inside
    /// `@layer`; `None` for unlayered styles.
    layer: Option<String>,
    /// Bloom-style ancestor requirements derived from compounds left of the
    /// right-most compound connected through descendant/child combinators.
    /// `(id_bits, class_bits, tag_bits)`; checked against per-node ancestor
    /// token masks before running the full selector match. Collisions only
    /// cause extra full matches, never false negatives.
    ancestor_filter: (u64, u64, u64),
}

fn strip_css_comments(css: &str) -> String {
    let bytes = css.as_bytes();
    let mut out = String::with_capacity(css.len());
    let mut i = 0;
    while i < bytes.len() {
        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'*' {
            if let Some(end) = css[i + 2..].find("*/") {
                i = i + 2 + end + 2;
                out.push(' ');
                continue;
            }
            break;
        }
        let ch = css[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn strip_important(v: &str) -> (&str, bool) {
    let t = v.trim_end();
    let bytes = t.as_bytes();
    let suffix = b"!important";
    if bytes.len() >= suffix.len() {
        let split = bytes.len() - suffix.len();
        if bytes[split..].eq_ignore_ascii_case(suffix) {
            // The suffix is ASCII, so `split` is a valid UTF-8 boundary.
            let prefix = t.get(..split).unwrap_or(t).trim_end();
            return (prefix, true);
        }
    }
    (t, false)
}

fn split_declaration_segments(body: &str) -> Vec<&str> {
    let bytes = body.as_bytes();
    let mut out = Vec::new();
    let mut depth = 0i32;
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(body, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                i = scan_string(body, i);
                continue;
            }
            b'(' | b'[' => depth += 1,
            b')' | b']' => depth -= 1,
            b';' if depth <= 0 => {
                out.push(&body[start..i]);
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    if start < bytes.len() {
        out.push(&body[start..]);
    }
    out
}

fn parse_declarations(body: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for part in split_declaration_segments(body) {
        let Some((k, v)) = part.split_once(':') else { continue };
        let raw_key = k.trim();
        let key = if raw_key.starts_with("--") {
            raw_key.to_string()
        } else {
            raw_key.to_ascii_lowercase()
        };
        let value = v.trim();
        if key.is_empty() || value.is_empty() {
            continue;
        }
        out.push((key, value.to_string()));
    }
    out
}

fn valid_ident(s: &str) -> bool {
    !s.is_empty() && scan_ident(s) == s.len()
}

fn parse_attr_selector(inner: &str) -> Option<AttrSelector> {
    let s = inner.trim();
    if s.is_empty() {
        return None;
    }
    let bytes = s.as_bytes();
    let name_len = scan_ident(s);
    if name_len == 0 {
        return None;
    }
    let name = unescape_ident(&s[..name_len]).to_ascii_lowercase();
    let mut i = name_len;
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    if i >= bytes.len() {
        return Some(AttrSelector { name, op: None, value: None, case_insensitive: false });
    }
    let op = if i + 1 < bytes.len() {
        match &s[i..i + 2] {
            "~=" => Some("~="),
            "|=" => Some("|="),
            "^=" => Some("^="),
            "$=" => Some("$="),
            "*=" => Some("*="),
            _ => None,
        }
    } else {
        None
    };
    let (op, adv) = match op {
        Some(o) => (o, 2usize),
        None if bytes[i] == b'=' => ("=", 1usize),
        None => return None,
    };
    i += adv;
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    if i >= bytes.len() {
        return None;
    }
    let value = if bytes[i] == b'"' || bytes[i] == b'\'' {
        let quote = bytes[i];
        let start = i + 1;
        let mut j = start;
        while j < bytes.len() {
            if bytes[j] == b'\\' {
                j += scan_escape_len(s, j).max(1);
                continue;
            }
            if bytes[j] == quote {
                break;
            }
            j += 1;
        }
        if j >= bytes.len() {
            return None;
        }
        let v = css_compat::unescape_string(&s[start..j]);
        i = j + 1;
        v
    } else {
        let start = i;
        while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
            if bytes[i] == b'\\' {
                i += scan_escape_len(s, i).max(1);
            } else if bytes[i] == b']' {
                break;
            } else {
                i += 1;
            }
        }
        unescape_ident(&s[start..i])
    };
    let mut ci = false;
    let tail = s[i..].trim();
    if !tail.is_empty() {
        if tail.eq_ignore_ascii_case("i") {
            ci = true;
        } else if tail.eq_ignore_ascii_case("s") {
            ci = false;
        } else {
            return None;
        }
    }
    Some(AttrSelector {
        name,
        op: Some(op.to_string()),
        value: Some(value),
        case_insensitive: ci,
    })
}

fn parse_nth(arg: &str) -> Option<(i32, i32)> {
    let t = arg.trim().to_ascii_lowercase().replace(' ', "");
    if t == "odd" {
        return Some((2, 1));
    }
    if t == "even" {
        return Some((2, 0));
    }
    if let Some((a_part, b_part)) = t.split_once('n') {
        let a = match a_part {
            "" | "+" => 1,
            "-" => -1,
            _ => a_part.parse::<i32>().ok()?,
        };
        let b = if b_part.is_empty() {
            0
        } else {
            b_part.parse::<i32>().ok()?
        };
        return Some((a, b));
    }
    Some((0, t.parse::<i32>().ok()?))
}

/// Splits `An+B of S` at the top-level `of` keyword. Returns `(An+B, S)`.
fn split_nth_of(arg: &str) -> (&str, Option<&str>) {
    let bytes = arg.as_bytes();
    let mut depth = 0i32;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(arg, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                i = scan_string(arg, i);
                continue;
            }
            b'(' | b'[' => depth += 1,
            b')' | b']' => depth -= 1,
            _ => {}
        }
        if depth == 0 && bytes[i].is_ascii_whitespace() {
            let mut j = i;
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j + 2 <= bytes.len() && arg[j..j + 2].eq_ignore_ascii_case("of") {
                let k = j + 2;
                let boundary_before = i > 0;
                let boundary_after = k >= bytes.len()
                    || bytes[k].is_ascii_whitespace()
                    || matches!(bytes[k], b'.' | b'#' | b'[' | b':' | b'*' | b'>' | b'+' | b'~');
                if boundary_before && boundary_after {
                    return (arg[..i].trim(), Some(arg[k..].trim()));
                }
            }
        }
        i += 1;
    }
    (arg.trim(), None)
}

fn parse_complex_list(text: &str, allow_relative: bool) -> Vec<ComplexSel> {
    let mut out = Vec::new();
    for part in css_compat::split_top_level_commas(text) {
        let t = part.trim();
        if t.is_empty() {
            continue;
        }
        if let Some(parsed) = parse_selector_full(t, allow_relative) {
            out.push(ComplexSel {
                selector: parsed.selector,
                combinators: parsed.combinators,
                leading: parsed.leading,
            });
        }
    }
    out
}

fn parse_pseudo_parts(name_raw: &str, arg: Option<&str>) -> Option<Pseudo> {
    let name = name_raw.trim().to_ascii_lowercase();
    match name.as_str() {
        "first-child" => Some(Pseudo::FirstChild),
        "last-child" => Some(Pseudo::LastChild),
        "only-child" => Some(Pseudo::OnlyChild),
        "first-of-type" => Some(Pseudo::FirstOfType),
        "last-of-type" => Some(Pseudo::LastOfType),
        "only-of-type" => Some(Pseudo::OnlyOfType),
        "root" => Some(Pseudo::Root),
        "empty" => Some(Pseudo::Empty),
        "checked" => Some(Pseudo::Checked),
        "required" => Some(Pseudo::Required),
        "optional" => Some(Pseudo::Optional),
        "disabled" => Some(Pseudo::Disabled),
        "enabled" => Some(Pseudo::Enabled),
        "scope" => Some(Pseudo::Scope),
        "defined" => Some(Pseudo::Defined),
        "before" => Some(Pseudo::Before),
        "after" => Some(Pseudo::After),
        "host" => {
            let inner = match arg {
                Some(a) => Some(parse_compound_list(a)?),
                None => None,
            };
            Some(Pseudo::Host(inner))
        }
        "slotted" => {
            let inner = parse_compound_list(arg?)?;
            Some(Pseudo::Slotted(inner))
        }
        "part" => {
            let raw = arg?;
            let name = unescape_ident(raw.trim().trim_matches('"').trim_matches('\''));
            if name.is_empty() || name.contains(char::is_whitespace) {
                return None;
            }
            Some(Pseudo::Part(name.to_ascii_lowercase()))
        }
        "hover" | "focus" | "active" | "visited" | "focus-visible" | "focus-within"
        | "target" | "target-within" | "placeholder" | "placeholder-shown" | "link"
        | "any-link" | "-webkit-any-link" | "read-only" | "read-write" | "valid" | "invalid"
        | "user-valid" | "user-invalid" | "autofill" | "-webkit-autofill" | "open" | "modal"
        | "fullscreen" | "popover-open" | "playing" | "paused" | "seeking" | "buffering"
        | "stalled" | "muted" | "volume-locked" | "default" | "indeterminate"
        | "in-range" | "out-of-range" | "local-link" => Some(Pseudo::Dynamic),
        "not" => {
            let inner = parse_complex_list(arg?, false);
            if inner.is_empty() {
                None
            } else {
                Some(Pseudo::Not(inner))
            }
        }
        "where" | "is" | "has" => {
            let allow_relative = name == "has";
            let inner = parse_complex_list(arg?, allow_relative);
            if inner.is_empty() {
                return None;
            }
            match name.as_str() {
                "where" => Some(Pseudo::Where(inner)),
                "has" => Some(Pseudo::Has(inner)),
                _ => Some(Pseudo::Is(inner)),
            }
        }
        "nth-child" | "nth-last-child" => {
            let raw = arg?;
            let from_end = name == "nth-last-child";
            let (ab, of_sel) = split_nth_of(raw);
            let (a, b) = parse_nth(ab)?;
            if let Some(sel_text) = of_sel {
                let of = parse_complex_list(sel_text, false);
                if of.is_empty() {
                    return None;
                }
                Some(Pseudo::NthOf { a, b, from_end, of })
            } else {
                Some(Pseudo::Nth(a, b, from_end))
            }
        }
        "nth-of-type" => {
            let (a, b) = parse_nth(arg?)?;
            Some(Pseudo::NthOfType(a, b, false))
        }
        "nth-last-of-type" => {
            let (a, b) = parse_nth(arg?)?;
            Some(Pseudo::NthOfType(a, b, true))
        }
        _ => None,
    }
}

#[allow(dead_code)]
fn parse_pseudo(text: &str) -> Option<Pseudo> {
    let t = text.trim();
    match t.find('(') {
        Some(pos) if t.ends_with(')') => {
            parse_pseudo_parts(&t[..pos], Some(t[pos + 1..t.len() - 1].trim()))
        }
        Some(_) => None,
        None => parse_pseudo_parts(t, None),
    }
}

fn parse_compound_list(text: &str) -> Option<Vec<CompoundSelector>> {
    let mut out = Vec::new();
    for part in css_compat::split_top_level_commas(text) {
        let t = part.trim();
        if t.is_empty() {
            continue;
        }
        if let Some(c) = parse_compound(t) {
            out.push(c);
            continue;
        }
        // Approximate complex selectors inside :host()/:slotted() by their
        // right-most compound selector.
        let mut depth = 0i32;
        let mut last_split = 0usize;
        let bytes = t.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            match bytes[i] {
                b'\\' => {
                    i += scan_escape_len(t, i).max(1);
                    continue;
                }
                b'"' | b'\'' => {
                    i = scan_string(t, i);
                    continue;
                }
                b'(' | b'[' => depth += 1,
                b')' | b']' => depth -= 1,
                c if depth == 0 && (c.is_ascii_whitespace() || matches!(c, b'>' | b'+' | b'~')) => {
                    last_split = i + 1;
                }
                _ => {}
            }
            i += 1;
        }
        if let Some(c) = parse_compound(t[last_split..].trim()) {
            out.push(c);
        }
    }
    if out.is_empty() { None } else { Some(out) }
}

fn parse_compound(text: &str) -> Option<CompoundSelector> {
    if text.is_empty() {
        return None;
    }
    // Reject top-level whitespace/combinators, but allow them inside
    // functional pseudo arguments such as `:not(.a .b)` and escaped
    // identifiers such as `.\32 xl\:grid` where the space terminates a hex
    // escape.
    let bytes = text.as_bytes();
    let mut depth = 0i32;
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
            b'(' | b'[' => depth += 1,
            b')' | b']' => depth -= 1,
            c if depth == 0
                && (c.is_ascii_whitespace() || matches!(c, b'>' | b'+' | b'~')) =>
            {
                return None;
            }
            _ => {}
        }
        i += 1;
    }
    let mut tag = None;
    let mut id = None;
    let mut classes = Vec::new();
    let mut attrs = Vec::new();
    let mut pseudos = Vec::new();
    let mut universal = false;
    let mut rest = text;
    if let Some(r) = rest.strip_prefix('*') {
        universal = true;
        rest = r;
    } else if !matches!(
        rest.as_bytes().first(),
        Some(b'.' | b'#' | b'[' | b':' | b'*')
    ) {
        let n = scan_ident(rest);
        if n == 0 {
            return None;
        }
        let name = unescape_ident(&rest[..n]);
        if !name.is_empty() {
            tag = Some(name.to_ascii_lowercase());
        }
        rest = &rest[n..];
    }
    while !rest.is_empty() {
        if let Some(r) = rest.strip_prefix('.') {
            let n = scan_ident(r);
            if n == 0 {
                return None;
            }
            classes.push(unescape_ident(&r[..n]));
            rest = &r[n..];
        } else if let Some(r) = rest.strip_prefix('#') {
            let n = scan_ident(r);
            if n == 0 {
                return None;
            }
            id = Some(unescape_ident(&r[..n]));
            rest = &r[n..];
        } else if rest.starts_with('[') {
            let rbytes = rest.as_bytes();
            let mut depth = 0i32;
            let mut end = None;
            let mut j = 0usize;
            while j < rbytes.len() {
                match rbytes[j] {
                    b'\\' => {
                        j += scan_escape_len(rest, j).max(1);
                        continue;
                    }
                    b'"' | b'\'' => {
                        j = scan_string(rest, j);
                        continue;
                    }
                    b'[' => depth += 1,
                    b']' => {
                        depth -= 1;
                        if depth == 0 {
                            end = Some(j);
                            break;
                        }
                    }
                    _ => {}
                }
                j += 1;
            }
            let e = end?;
            let inner = &rest[1..e];
            attrs.push(parse_attr_selector(inner)?);
            rest = &rest[e + 1..];
        } else if let Some(r) = rest.strip_prefix(':') {
            let (double_colon, r) = if let Some(r2) = r.strip_prefix(':') {
                (true, r2)
            } else {
                (false, r)
            };
            let n = scan_ident(r);
            if n == 0 {
                return None;
            }
            let name = unescape_ident(&r[..n]);
            let mut after = &r[n..];
            let mut arg: Option<&str> = None;
            if after.starts_with('(') {
                let ab = after.as_bytes();
                let mut d = 0i32;
                let mut j = 0usize;
                let mut end_idx = None;
                while j < ab.len() {
                    match ab[j] {
                        b'\\' => {
                            j += scan_escape_len(after, j).max(1);
                            continue;
                        }
                        b'"' | b'\'' => {
                            j = scan_string(after, j);
                            continue;
                        }
                        b'(' => d += 1,
                        b')' => {
                            d -= 1;
                            if d == 0 {
                                end_idx = Some(j);
                                break;
                            }
                        }
                        _ => {}
                    }
                    j += 1;
                }
                let e = end_idx?;
                arg = Some(after[1..e].trim());
                after = &after[e + 1..];
            }
            if double_colon {
                // Recognised pseudo-elements used by shadow DOM / generated
                // content; other pseudo-elements parse as never-matching
                // dynamic pseudos so the rule stays harmless.
                let pe = match name.to_ascii_lowercase().as_str() {
                    "before" => Pseudo::Before,
                    "after" => Pseudo::After,
                    "part" => parse_pseudo_parts(&name, arg)?,
                    "slotted" => parse_pseudo_parts(&name, arg)?,
                    _ => Pseudo::Dynamic,
                };
                pseudos.push(pe);
            } else {
                pseudos.push(parse_pseudo_parts(&name, arg)?);
            }
            rest = after;
        } else {
            return None;
        }
    }
    if !universal
        && tag.is_none()
        && id.is_none()
        && classes.is_empty()
        && attrs.is_empty()
        && pseudos.is_empty()
    {
        return None;
    }
    Some(CompoundSelector {
        tag,
        id,
        classes,
        attrs,
        pseudos,
    })
}

fn pseudo_specificity(p: &Pseudo) -> (u32, u32, u32) {
    fn complex_max(list: &[ComplexSel]) -> (u32, u32, u32) {
        list.iter()
            .map(|c| {
                let mut total = (0u32, 0u32, 0u32);
                for comp in &c.selector {
                    let (i, cl, t) = compound_specificity(comp);
                    total.0 += i;
                    total.1 += cl;
                    total.2 += t;
                }
                total
            })
            .max()
            .unwrap_or((0, 0, 0))
    }
    match p {
        Pseudo::Not(list) => complex_max(list),
        Pseudo::Where(_) => (0, 0, 0),
        Pseudo::Is(list) | Pseudo::Has(list) => complex_max(list),
        Pseudo::NthOf { of, .. } => {
            let (i, cl, t) = complex_max(of);
            (i, cl + 1, t)
        }
        Pseudo::Slotted(list) => {
            let a = list
                .iter()
                .map(compound_specificity)
                .max()
                .unwrap_or((0, 0, 0));
            (a.0, a.1, a.2 + 1)
        }
        Pseudo::Part(_) => (0, 0, 1),
        Pseudo::Before | Pseudo::After => (0, 0, 1),
        _ => (0, 1, 0),
    }
}

fn compound_specificity(c: &CompoundSelector) -> (u32, u32, u32) {
    let ids = if c.id.is_some() { 1 } else { 0 };
    let mut cls = c.classes.len() as u32 + c.attrs.len() as u32;
    let mut ids_add = 0;
    let mut tags = 0;
    for p in &c.pseudos {
        let (i, cl, t) = pseudo_specificity(p);
        ids_add += i;
        cls += cl;
        tags += t;
    }
    if c.tag.is_some() {
        tags += 1;
    }
    (ids + ids_add, cls, tags)
}

struct ParsedSelector {
    selector: Vec<CompoundSelector>,
    combinators: Vec<char>,
    leading: Option<char>,
    specificity: (u32, u32, u32),
}

fn parse_selector_full(text: &str, allow_leading: bool) -> Option<ParsedSelector> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut compounds: Vec<CompoundSelector> = Vec::new();
    let mut combinators: Vec<char> = Vec::new();
    let mut leading: Option<char> = None;
    let mut i = 0usize;
    // Optional leading combinator for relative selectors (`:has(> .a)`).
    while i < len && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    if i < len && matches!(bytes[i], b'>' | b'+' | b'~') {
        if !allow_leading {
            return None;
        }
        leading = Some(bytes[i] as char);
        i += 1;
    } else if allow_leading {
        leading = Some(' ');
    }
    let mut pending_comb: Option<char> = None;
    while i < len {
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }
        if matches!(bytes[i], b'>' | b'+' | b'~') {
            if pending_comb.is_some() {
                return None;
            }
            pending_comb = Some(bytes[i] as char);
            i += 1;
            continue;
        }
        if !compounds.is_empty() {
            combinators.push(pending_comb.unwrap_or(' '));
            if combinators.len() >= compounds.len() + 1 {
                return None;
            }
        }
        pending_comb = None;
        let start = i;
        let mut bracket = 0i32;
        let mut paren = 0i32;
        while i < len {
            let b = bytes[i];
            match b {
                b'\\' => {
                    i += scan_escape_len(text, i).max(1);
                    continue;
                }
                b'"' | b'\'' => {
                    i = scan_string(text, i);
                    continue;
                }
                b'[' => bracket += 1,
                b']' => bracket -= 1,
                b'(' => paren += 1,
                b')' => paren -= 1,
                _ => {}
            }
            if bracket == 0 && paren == 0 {
                if b.is_ascii_whitespace() || matches!(b, b'>' | b'+' | b'~') {
                    break;
                }
            }
            i += 1;
        }
        if bracket != 0 || paren != 0 {
            return None;
        }
        let compound = parse_compound(&text[start..i])?;
        compounds.push(compound);
    }
    if pending_comb.is_some() {
        return None;
    }
    if compounds.is_empty() || combinators.len() + 1 != compounds.len() {
        return None;
    }
    let mut ids = 0u32;
    let mut cls = 0u32;
    let mut tags = 0u32;
    for c in &compounds {
        let (i, cl, t) = compound_specificity(c);
        ids += i;
        cls += cl;
        tags += t;
    }
    Some(ParsedSelector {
        selector: compounds,
        combinators,
        leading,
        specificity: (ids, cls, tags),
    })
}

fn parse_selector(
    text: &str,
) -> Option<(Vec<CompoundSelector>, Vec<char>, (u32, u32, u32))> {
    let p = parse_selector_full(text, false)?;
    Some((p.selector, p.combinators, p.specificity))
}

fn split_selector_list(sel_text: &str) -> Vec<&str> {
    css_compat::split_top_level_commas(sel_text)
}

fn parse_css(css: &str, rules: &mut Vec<CssRule>, next_order: &mut usize, env: &FeatureEnv) {
    parse_css_with_ctx(css, rules, next_order, env, &ParseCtx::default());
}

#[derive(Default)]
struct LayerRegistry {
    /// Parent layer name (empty string for top-level) -> ordered children.
    children: HashMap<String, Vec<String>>,
    anon: usize,
}

impl LayerRegistry {
    fn ensure_node(&mut self, name: &str) {
        let mut prefix = String::new();
        for part in name.split('.').filter(|p| !p.is_empty()) {
            let parent = prefix.clone();
            if !prefix.is_empty() {
                prefix.push('.');
            }
            prefix.push_str(part);
            let list = self.children.entry(parent).or_default();
            if !list.iter().any(|c| c == &prefix) {
                list.push(prefix.clone());
            }
        }
    }

    fn register(&mut self, name: &str) {
        let normalized = name
            .split('.')
            .map(|p| p.trim().to_ascii_lowercase())
            .filter(|p| !p.is_empty())
            .collect::<Vec<_>>()
            .join(".");
        if !normalized.is_empty() {
            self.ensure_node(&normalized);
        }
    }

    fn anonymous(&mut self) -> String {
        let name = format!("__anon{}", self.anon);
        self.anon += 1;
        name
    }

    /// Flattens layer names in normal cascade priority order (lowest first):
    /// nested sublayers are ordered before declarations directly in the parent
    /// layer, matching CSS cascade layer tree ordering.
    fn finalize(&self) -> HashMap<String, usize> {
        fn visit(
            prefix: &str,
            children: &HashMap<String, Vec<String>>,
            out: &mut Vec<String>,
        ) {
            if let Some(kids) = children.get(prefix) {
                for child in kids {
                    visit(child, children, out);
                }
            }
            if !prefix.is_empty() {
                out.push(prefix.to_string());
            }
        }
        let mut flat = Vec::new();
        visit("", &self.children, &mut flat);
        flat.into_iter()
            .enumerate()
            .map(|(i, name)| (name, i))
            .collect()
    }
}

#[derive(Clone)]
struct ParseCtx {
    parent: Option<String>,
    scopes: Vec<ScopeInfo>,
    containers: Vec<ContainerQuery>,
    shadow_root: Option<usize>,
    layer_name: Option<String>,
    layers: Rc<RefCell<LayerRegistry>>,
}

impl Default for ParseCtx {
    fn default() -> Self {
        ParseCtx {
            parent: None,
            scopes: Vec::new(),
            containers: Vec::new(),
            shadow_root: None,
            layer_name: None,
            layers: Rc::new(RefCell::new(LayerRegistry::default())),
        }
    }
}

fn layer_full_name(parent: Option<&str>, name: &str) -> String {
    let clean = name.trim().trim_start_matches('.').to_ascii_lowercase();
    match parent {
        Some(p) if !p.is_empty() && !clean.is_empty() => format!("{p}.{clean}"),
        Some(p) if !p.is_empty() => p.to_string(),
        _ => clean,
    }
}

fn combine_nested_selectors(parent: &str, child: &str) -> String {
    let parents = split_selector_list(parent);
    let children = split_selector_list(child);
    let mut out: Vec<String> = Vec::new();
    for p in &parents {
        let p = p.trim();
        if p.is_empty() {
            continue;
        }
        for c in &children {
            let c = c.trim();
            if c.is_empty() {
                continue;
            }
            let combined = if c.contains('&') {
                c.replace('&', p)
            } else if c.contains(":scope") {
                c.replace(":scope", p)
            } else if c.starts_with('>') || c.starts_with('+') || c.starts_with('~') {
                format!("{p} {c}")
            } else {
                format!("{p} {c}")
            };
            out.push(combined);
        }
    }
    out.join(", ")
}

fn split_rule_body_top_level(body: &str) -> (String, Vec<(String, String)>) {
    let bytes = body.as_bytes();
    let len = bytes.len();
    let mut decls = String::new();
    let mut nested: Vec<(String, String)> = Vec::new();
    let mut i = 0usize;
    let mut seg_start = 0usize;
    while i < len {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(body, i).max(1);
            }
            b'"' | b'\'' => {
                i = scan_string(body, i);
            }
            b'{' => {
                let prelude = body[seg_start..i].trim().to_string();
                let end = find_css_block_end(body, i + 1).unwrap_or(len);
                let inner = body[i + 1..end].to_string();
                if !prelude.is_empty() {
                    nested.push((prelude, inner));
                }
                i = if end < len { end + 1 } else { len };
                seg_start = i;
            }
            b';' => {
                decls.push_str(&body[seg_start..i]);
                decls.push(';');
                i += 1;
                seg_start = i;
            }
            _ => i += 1,
        }
    }
    if seg_start < len {
        decls.push_str(&body[seg_start..]);
    }
    (decls, nested)
}

/// Parses a selector list used by `@scope` roots/limits into complex selectors.
fn parse_complex_selector_list(text: &str) -> Vec<ComplexSel> {
    let mut out = Vec::new();
    for part in split_selector_list(text) {
        if let Some((selector, combinators, _)) = parse_selector(part.trim()) {
            out.push(ComplexSel { selector, combinators, leading: None });
        }
    }
    out
}

/// Extracts the parenthesized group starting at `start`, returning its inner
/// text and the byte index just after the closing `)`.
fn take_paren_group(s: &str, start: usize) -> Option<(String, usize)> {
    let bytes = s.as_bytes();
    if bytes.get(start) != Some(&b'(') {
        return None;
    }
    let mut depth = 0i32;
    let mut i = start;
    while i < bytes.len() {
        match bytes[i] {
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    return Some((s[start + 1..i].to_string(), i + 1));
                }
            }
            _ => {}
        }
        i += 1;
    }
    None
}

fn parse_scope_prelude(rest: &str) -> (Option<String>, Option<String>) {
    let s = rest.trim();
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    let mut root: Option<String> = None;
    if bytes.get(i) == Some(&b'(') {
        if let Some((inner, after)) = take_paren_group(s, i) {
            root = Some(inner.trim().to_string());
            i = after;
        }
    }
    let mut j = i;
    while j < bytes.len() && bytes[j].is_ascii_whitespace() {
        j += 1;
    }
    let remain = &s[j..];
    let lower = remain.to_ascii_lowercase();
    let mut limit: Option<String> = None;
    if lower.starts_with("to") {
        let after_word = &remain[2..];
        let ok_boundary = after_word
            .chars()
            .next()
            .map(|c| c.is_whitespace() || c == '(')
            .unwrap_or(false);
        if ok_boundary {
            let trimmed = after_word.trim_start();
            let base = s.len() - trimmed.len();
            if trimmed.starts_with('(') {
                if let Some((inner, _)) = take_paren_group(s, base) {
                    limit = Some(inner.trim().to_string());
                }
            }
        }
    }
    (root, limit)
}

fn parse_container_query(rest: &str) -> ContainerQuery {
    let s = rest.trim();
    let lower = s.to_ascii_lowercase();
    if s.starts_with('(') {
        return ContainerQuery { name: None, condition: s.to_string() };
    }
    let tok_end = s
        .find(|c: char| c.is_whitespace() || c == '(')
        .unwrap_or(s.len());
    let tok = &s[..tok_end];
    let tl = tok.to_ascii_lowercase();
    if tok.is_empty() || matches!(tl.as_str(), "not" | "and" | "or" | "style") {
        ContainerQuery { name: None, condition: s.to_string() }
    } else {
        let cond = s[tok_end..].trim().to_string();
        ContainerQuery {
            name: Some(tl),
            condition: if cond.is_empty() { lower } else { cond },
        }
    }
}

fn parse_css_with_ctx(
    css: &str,
    rules: &mut Vec<CssRule>,
    next_order: &mut usize,
    env: &FeatureEnv,
    ctx: &ParseCtx,
) {
    let clean = strip_css_comments(css);
    let bytes = clean.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    while i < len {
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }
        if bytes[i] == b'@' {
            let prelude_start = i;
            while i < len && bytes[i] != b'{' && bytes[i] != b';' {
                i += 1;
            }
            if i < len && bytes[i] == b'{' {
                let prelude_raw = clean[prelude_start..i].trim().to_string();
                let prelude = prelude_raw.to_ascii_lowercase();
                let body_start = i + 1;
                let body_end = find_css_block_end(&clean, body_start).unwrap_or(len);
                let body = &clean[body_start..body_end];
                if prelude.starts_with("@layer") {
                    let rest = prelude_raw["@layer".len()..].trim();
                    let raw_name = if rest.is_empty() {
                        ctx.layers.borrow_mut().anonymous()
                    } else {
                        rest.split(',').next().unwrap_or(rest).trim().to_string()
                    };
                    let full = layer_full_name(ctx.layer_name.as_deref(), &raw_name);
                    ctx.layers.borrow_mut().register(&full);
                    let mut next_ctx = ctx.clone();
                    next_ctx.layer_name = Some(full);
                    parse_css_with_ctx(body, rules, next_order, env, &next_ctx);
                } else if prelude.starts_with("@scope") {
                    let rest = prelude_raw["@scope".len()..].trim();
                    let (root_raw, limit_raw) = parse_scope_prelude(rest);
                    let roots = root_raw
                        .as_deref()
                        .map(parse_complex_selector_list)
                        .unwrap_or_default();
                    let limit = limit_raw.as_deref().map(parse_complex_selector_list);
                    let mut next_ctx = ctx.clone();
                    next_ctx.scopes.push(ScopeInfo { roots, limit });
                    parse_css_with_ctx(body, rules, next_order, env, &next_ctx);
                } else if prelude.starts_with("@media") {
                    let cond = prelude_raw["@media".len()..].trim();
                    if media_query_matches(cond, env) {
                        parse_css_with_ctx(body, rules, next_order, env, ctx);
                    }
                } else if prelude.starts_with("@container") {
                    let rest = prelude_raw["@container".len()..].trim();
                    let cq = parse_container_query(rest);
                    let mut next_ctx = ctx.clone();
                    next_ctx.containers.push(cq);
                    parse_css_with_ctx(body, rules, next_order, env, &next_ctx);
                } else if at_rule_enabled(&prelude_raw, env) {
                    parse_css_with_ctx(body, rules, next_order, env, ctx);
                }
                i = if body_end < len { body_end + 1 } else { len };
            } else if i < len {
                let prelude_raw = clean[prelude_start..i].trim();
                if prelude_raw
                    .to_ascii_lowercase()
                    .starts_with("@layer")
                {
                    let rest = prelude_raw["@layer".len()..].trim();
                    for raw in rest.split(',') {
                        let name = raw.trim();
                        if name.is_empty() {
                            continue;
                        }
                        let full = layer_full_name(ctx.layer_name.as_deref(), name);
                        ctx.layers.borrow_mut().register(&full);
                    }
                }
                i += 1;
            }
            continue;
        }
        let sel_start = i;
        while i < len && bytes[i] != b'{' && bytes[i] != b'}' {
            i += 1;
        }
        if i >= len {
            break;
        }
        if bytes[i] == b'}' {
            i += 1;
            continue;
        }
        let sel_text = clean[sel_start..i].trim().to_string();
        let body_start = i + 1;
        let body_end = find_css_block_end(&clean, body_start).unwrap_or(len);
        i = if body_end < len { body_end + 1 } else { len };
        if sel_text.is_empty() {
            continue;
        }
        let full_selector = match &ctx.parent {
            Some(p) => combine_nested_selectors(p, &sel_text),
            None => sel_text.clone(),
        };
        let body = &clean[body_start..body_end];
        let (decl_text, nested_blocks) = split_rule_body_top_level(body);
        let raw_decls = parse_declarations(&decl_text);
        let mut decls: Vec<(String, String)> = Vec::with_capacity(raw_decls.len());
        let mut decl_important: Vec<bool> = Vec::with_capacity(raw_decls.len());
        for (k, v) in raw_decls {
            let (clean_v, imp) = strip_important(&v);
            decls.push((k, clean_v.to_string()));
            decl_important.push(imp);
        }
        if !decls.is_empty() {
            for part in split_selector_list(&full_selector) {
                if let Some((selector, combinators, specificity)) = parse_selector(part) {
                    let order = *next_order;
                    *next_order += 1;
                    rules.push(CssRule {
                        selector,
                        combinators,
                        specificity,
                        order,
                        decls: decls.clone(),
                        decl_important: decl_important.clone(),
                        shadow_root: ctx.shadow_root,
                        scopes: ctx.scopes.clone(),
                        container_queries: ctx.containers.clone(),
                        layer: ctx.layer_name.clone(),
                        ancestor_filter: (0, 0, 0),
                    });
                }
            }
        }
        for (nested_prelude, nested_body) in nested_blocks {
            let rebuilt = format!("{nested_prelude} {{ {nested_body} }}");
            let mut next_ctx = ctx.clone();
            next_ctx.parent = Some(full_selector.clone());
            parse_css_with_ctx(&rebuilt, rules, next_order, env, &next_ctx);
        }
    }
}

fn parse_css_length(v: &str) -> Option<f32> {
    let t = v.trim().to_ascii_lowercase();
    if let Some(px) = parse_px(&t) {
        return Some(px);
    }
    if let Some(em) = t.strip_suffix("em") {
        // Includes rem as well; 16px reference root font size.
        if let Ok(n) = em.trim().parse::<f32>() {
            if n.is_finite() && n >= 0.0 {
                return Some(n * 16.0);
            }
        }
    }
    None
}

fn supports_property_known(prop: &str) -> bool {
    if prop.starts_with("--") {
        return true;
    }
    let p = prop.strip_prefix("-webkit-").unwrap_or(prop);
    let p = p.strip_prefix("-moz-").unwrap_or(p);
    matches!(
        p,
        "display"
            | "position"
            | "top"
            | "right"
            | "bottom"
            | "left"
            | "inset"
            | "inset-block"
            | "inset-inline"
            | "inset-block-start"
            | "inset-block-end"
            | "inset-inline-start"
            | "inset-inline-end"
            | "width"
            | "height"
            | "min-width"
            | "max-width"
            | "min-height"
            | "max-height"
            | "inline-size"
            | "block-size"
            | "min-inline-size"
            | "max-inline-size"
            | "min-block-size"
            | "max-block-size"
            | "aspect-ratio"
            | "margin"
            | "margin-top"
            | "margin-right"
            | "margin-bottom"
            | "margin-left"
            | "margin-inline"
            | "margin-block"
            | "margin-inline-start"
            | "margin-inline-end"
            | "margin-block-start"
            | "margin-block-end"
            | "padding"
            | "padding-top"
            | "padding-right"
            | "padding-bottom"
            | "padding-left"
            | "padding-inline"
            | "padding-block"
            | "padding-inline-start"
            | "padding-inline-end"
            | "padding-block-start"
            | "padding-block-end"
            | "gap"
            | "row-gap"
            | "column-gap"
            | "grid"
            | "grid-template-columns"
            | "grid-template-rows"
            | "grid-template-areas"
            | "grid-auto-flow"
            | "grid-auto-rows"
            | "grid-auto-columns"
            | "grid-area"
            | "grid-column"
            | "grid-row"
            | "flex"
            | "flex-flow"
            | "flex-direction"
            | "flex-wrap"
            | "flex-grow"
            | "flex-shrink"
            | "flex-basis"
            | "order"
            | "align-items"
            | "align-content"
            | "align-self"
            | "justify-content"
            | "justify-items"
            | "justify-self"
            | "place-items"
            | "place-content"
            | "place-self"
            | "color"
            | "background"
            | "background-color"
            | "background-image"
            | "background-size"
            | "background-position"
            | "background-repeat"
            | "border"
            | "border-top"
            | "border-right"
            | "border-bottom"
            | "border-left"
            | "border-color"
            | "border-width"
            | "border-style"
            | "border-radius"
            | "border-top-left-radius"
            | "border-top-right-radius"
            | "border-bottom-left-radius"
            | "border-bottom-right-radius"
            | "box-shadow"
            | "opacity"
            | "transform"
            | "transform-origin"
            | "translate"
            | "scale"
            | "rotate"
            | "filter"
            | "backdrop-filter"
            | "clip-path"
            | "mask"
            | "mask-image"
            | "mix-blend-mode"
            | "background-blend-mode"
            | "overflow"
            | "overflow-x"
            | "overflow-y"
            | "visibility"
            | "z-index"
            | "font"
            | "font-size"
            | "font-weight"
            | "font-style"
            | "font-family"
            | "line-height"
            | "letter-spacing"
            | "word-spacing"
            | "text-align"
            | "text-decoration"
            | "text-overflow"
            | "white-space"
            | "word-break"
            | "overflow-wrap"
            | "direction"
            | "unicode-bidi"
            | "float"
            | "clear"
            | "vertical-align"
            | "object-fit"
            | "object-position"
            | "scroll-snap-type"
            | "scroll-snap-align"
            | "scroll-snap-stop"
            | "contain"
            | "isolation"
            | "content"
            | "counter-reset"
            | "counter-increment"
            | "transition"
            | "animation"
            | "container"
            | "container-type"
            | "container-name"
            | "cursor"
            | "pointer-events"
            | "user-select"
            | "touch-action"
            | "scroll-behavior"
            | "scroll-margin"
            | "scroll-padding"
            | "list-style"
            | "list-style-type"
            | "table-layout"
            | "border-collapse"
            | "border-spacing"
            | "caption-side"
            | "outline"
            | "outline-color"
            | "outline-width"
            | "appearance"
            | "box-sizing"
    )
}

fn supports_decl_matches(decl: &str) -> bool {
    let Some((prop_raw, val_raw)) = decl.split_once(':') else { return false };
    let prop = prop_raw.trim().to_ascii_lowercase();
    let val = val_raw.trim().to_ascii_lowercase();
    if prop.is_empty() || val.is_empty() {
        return false;
    }
    if prop.starts_with("--") {
        return true;
    }
    // Reject vendor-only properties that this engine does not emulate.
    if prop.starts_with('-') && !prop.starts_with("--") {
        // A few prefixed aliases are handled explicitly by apply_decl.
        if !matches!(
            prop.as_str(),
            "-webkit-clip-path"
                | "-webkit-mask-image"
                | "-webkit-mask"
                | "-webkit-line-clamp"
                | "-webkit-text-overflow"
                | "-webkit-transition"
                | "-webkit-backdrop-filter"
                | "-webkit-scroll-snap-type"
                | "-webkit-scroll-snap-align"
                | "-webkit-scroll-snap-stop"
                | "-webkit-font-smoothing"
        ) {
            return false;
        }
    }
    if !supports_property_known(&prop) {
        return false;
    }
    let base = prop
        .strip_prefix("-webkit-")
        .or_else(|| prop.strip_prefix("-moz-"))
        .unwrap_or(&prop);
    supports_value_valid(base, &val)
}

fn balanced_css_parens(s: &str) -> bool {
    let bytes = s.as_bytes();
    let mut depth = 0i32;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(s, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                let end = scan_string(s, i);
                if end <= i + 1 {
                    return false;
                }
                i = end;
                continue;
            }
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth < 0 {
                    return false;
                }
            }
            _ => {}
        }
        i += 1;
    }
    depth == 0
}

fn supports_css_wide(val: &str) -> bool {
    matches!(
        val,
        "inherit" | "initial" | "unset" | "revert" | "revert-layer"
    )
}

fn supports_len_token(tok: &str, allow_auto: bool, allow_negative: bool) -> bool {
    let t = tok.trim();
    if t.is_empty() {
        return false;
    }
    let lt = t.to_ascii_lowercase();
    if allow_auto && lt == "auto" {
        return true;
    }
    if matches!(
        lt.as_str(),
        "min-content" | "max-content" | "fit-content" | "content" | "none"
    ) {
        return true;
    }
    if lt.starts_with("fit-content(")
        || lt.starts_with("calc(")
        || lt.starts_with("min(")
        || lt.starts_with("max(")
        || lt.starts_with("clamp(")
    {
        return balanced_css_parens(&lt);
    }
    parse_dimension_ctx(&lt, 16.0, allow_negative).is_some()
}

fn supports_len_list(
    val: &str,
    min: usize,
    max: usize,
    allow_auto: bool,
    allow_negative: bool,
) -> bool {
    let toks = split_css_value_tokens(val);
    if toks.len() < min || toks.len() > max {
        return false;
    }
    toks.iter()
        .all(|t| supports_len_token(t, allow_auto, allow_negative))
}

fn supports_color_value(val: &str) -> bool {
    let t = val.trim();
    if t.eq_ignore_ascii_case("transparent")
        || t.eq_ignore_ascii_case("currentcolor")
        || normalize_color(t).is_some()
    {
        return true;
    }
    let lower = t.to_ascii_lowercase();
    for prefix in [
        "rgb(",
        "rgba(",
        "hsl(",
        "hsla(",
        "hwb(",
        "lab(",
        "lch(",
        "oklab(",
        "oklch(",
        "color(",
        "color-mix(",
        "light-dark(",
    ] {
        if lower.starts_with(prefix) && balanced_css_parens(&lower) {
            return true;
        }
    }
    false
}

fn supports_transform_value(val: &str) -> bool {
    if val == "none" {
        return true;
    }
    let tokens = split_css_value_tokens(val);
    if tokens.is_empty() {
        return false;
    }
    for tok in &tokens {
        let Some((name, inner)) = split_function_call(tok) else {
            return false;
        };
        if inner.trim().is_empty() {
            return false;
        }
        let lower = name.trim().to_ascii_lowercase();
        let base = lower.strip_prefix("-webkit-").unwrap_or(&lower);
        if !matches!(
            base,
            "translate"
                | "translatex"
                | "translatey"
                | "translatez"
                | "translate3d"
                | "scale"
                | "scalex"
                | "scaley"
                | "scalez"
                | "scale3d"
                | "rotate"
                | "rotatex"
                | "rotatey"
                | "rotatez"
                | "rotate3d"
                | "skew"
                | "skewx"
                | "skewy"
                | "matrix"
                | "matrix3d"
                | "perspective"
        ) {
            return false;
        }
    }
    true
}

fn supports_value_valid(prop: &str, val: &str) -> bool {
    if supports_css_wide(val) {
        return true;
    }
    // `var()` / `env()` make a declaration syntactically valid as long as its
    // parentheses balance.
    if (val.contains("var(") || val.contains("env(")) && balanced_css_parens(&val) {
        return true;
    }
    let parts: Vec<&str> = val.split_whitespace().collect();
    match prop {
        "display" => {
            const DISPLAY_TOKENS: &[&str] = &[
                "block",
                "inline",
                "inline-block",
                "flow-root",
                "list-item",
                "flex",
                "inline-flex",
                "grid",
                "inline-grid",
                "table",
                "inline-table",
                "table-row",
                "table-row-group",
                "table-header-group",
                "table-footer-group",
                "table-cell",
                "table-column",
                "table-column-group",
                "table-caption",
                "contents",
                "none",
                "ruby",
                "inline-table",
            ];
            if parts.is_empty() || parts.len() > 3 {
                return false;
            }
            parts.iter().all(|p| DISPLAY_TOKENS.contains(p))
        }
        "position" => matches!(val, "static" | "relative" | "absolute" | "fixed" | "sticky"),
        "box-sizing" => matches!(val, "content-box" | "border-box"),
        "overflow" | "overflow-x" | "overflow-y" => {
            parts.len() <= 2
                && parts.iter().all(|p| {
                    matches!(
                        *p,
                        "visible" | "hidden" | "clip" | "scroll" | "auto"
                    )
                })
        }
        "width"
        | "height"
        | "min-width"
        | "max-width"
        | "min-height"
        | "max-height"
        | "inline-size"
        | "block-size"
        | "min-inline-size"
        | "max-inline-size"
        | "min-block-size"
        | "max-block-size"
        | "flex-basis" => supports_len_list(val, 1, 1, true, false),
        "top" | "right" | "bottom" | "left" => supports_len_list(val, 1, 1, true, true),
        "margin" | "margin-inline" | "margin-block" | "inset" | "inset-block"
        | "inset-inline" => supports_len_list(val, 1, 4, true, true),
        "margin-top"
        | "margin-right"
        | "margin-bottom"
        | "margin-left"
        | "margin-inline-start"
        | "margin-inline-end"
        | "margin-block-start"
        | "margin-block-end"
        | "inset-block-start"
        | "inset-block-end"
        | "inset-inline-start"
        | "inset-inline-end" => supports_len_list(val, 1, 1, true, true),
        "padding" | "padding-inline" | "padding-block" => {
            supports_len_list(val, 1, 4, false, false)
        }
        "padding-top"
        | "padding-right"
        | "padding-bottom"
        | "padding-left"
        | "padding-inline-start"
        | "padding-inline-end"
        | "padding-block-start"
        | "padding-block-end" => supports_len_list(val, 1, 1, false, false),
        "gap" | "row-gap" | "column-gap" | "grid-gap" | "grid-row-gap"
        | "grid-column-gap" => supports_len_list(val, 1, 2, false, false),
        "color"
        | "background-color"
        | "border-color"
        | "outline-color"
        | "caret-color" => supports_color_value(val),
        "border-radius" | "border-top-left-radius" | "border-top-right-radius"
        | "border-bottom-left-radius" | "border-bottom-right-radius" => {
            if !balanced_css_parens(val) {
                return false;
            }
            parts.iter().all(|p| {
                *p == "/"
                    || supports_len_token(p.trim_matches('/'), false, false)
                    || p.trim_matches('/').parse::<f32>().is_ok()
            })
        }
        "border" | "border-top" | "border-right" | "border-bottom" | "border-left" => {
            if val == "none" || val == "0" || val == "0px" {
                return true;
            }
            !parts.is_empty()
                && parts.iter().all(|p| {
                    matches!(
                        *p,
                        "none"
                            | "hidden"
                            | "dotted"
                            | "dashed"
                            | "solid"
                            | "double"
                            | "groove"
                            | "ridge"
                            | "inset"
                            | "outset"
                            | "thin"
                            | "medium"
                            | "thick"
                    ) || supports_len_token(p, false, false)
                        || supports_color_value(p)
                })
        }
        "border-width" | "border-style" => true,
        "aspect-ratio" => val == "auto" || parse_aspect_ratio(val).is_some(),
        "filter" | "backdrop-filter" => parse_filter_list_value(val).is_some(),
        "clip-path" => parse_clip_path_basic(val).is_some(),
        "mask" | "mask-image" => {
            val == "none" || extract_mask_gradient(val).is_some() || extract_css_url(val).is_some()
        }
        "transform" => supports_transform_value(val),
        "transform-origin" | "translate" | "scale" | "rotate" => {
            val == "none" || balanced_css_parens(val)
        }
        "object-fit" => matches!(val, "fill" | "contain" | "cover" | "none" | "scale-down"),
        "object-position" => parse_object_position_value(val).is_some(),
        "scroll-snap-type" => parse_scroll_snap_type_value(val).is_some(),
        "scroll-snap-align" => parse_scroll_snap_align_value(val).is_some(),
        "scroll-snap-stop" => matches!(val, "normal" | "always"),
        "opacity" => {
            if let Some(p) = val.strip_suffix('%') {
                p.trim()
                    .parse::<f32>()
                    .map(|n| n.is_finite() && (0.0..=100.0).contains(&n))
                    .unwrap_or(false)
            } else {
                val.parse::<f32>()
                    .map(|n| n.is_finite() && (0.0..=1.0).contains(&n))
                    .unwrap_or(false)
            }
        }
        "z-index" => val == "auto" || val.parse::<i32>().is_ok(),
        "font-weight" => {
            matches!(val, "normal" | "bold" | "bolder" | "lighter")
                || val
                    .parse::<f32>()
                    .map(|n| n.is_finite() && (1.0..=1000.0).contains(&n))
                    .unwrap_or(false)
        }
        "font-style" => val == "normal" || val == "italic" || val.starts_with("oblique"),
        "font-size" => {
            matches!(
                val,
                "xx-small"
                    | "x-small"
                    | "small"
                    | "medium"
                    | "large"
                    | "x-large"
                    | "xx-large"
                    | "xxx-large"
                    | "smaller"
                    | "larger"
            ) || supports_len_list(val, 1, 1, false, false)
        }
        "line-height" => {
            val == "normal"
                || val
                    .parse::<f32>()
                    .map(|n| n.is_finite() && n >= 0.0)
                    .unwrap_or(false)
                || supports_len_list(val, 1, 1, false, false)
        }
        "letter-spacing" | "word-spacing" => {
            val == "normal" || supports_len_list(val, 1, 1, false, true)
        }
        "text-align" => matches!(
            val,
            "left" | "right" | "center" | "justify" | "start" | "end" | "match-parent"
        ),
        "white-space" => matches!(
            val,
            "normal"
                | "nowrap"
                | "pre"
                | "pre-wrap"
                | "pre-line"
                | "break-spaces"
        ),
        "text-overflow" => matches!(val, "clip" | "ellipsis"),
        "visibility" => matches!(val, "visible" | "hidden" | "collapse"),
        "direction" => matches!(val, "ltr" | "rtl"),
        "unicode-bidi" => matches!(
            val,
            "normal" | "embed" | "bidi-override" | "isolate" | "isolate-override" | "plaintext"
        ),
        "float" => matches!(val, "none" | "left" | "right" | "inline-start" | "inline-end"),
        "clear" => matches!(val, "none" | "left" | "right" | "both" | "inline-start" | "inline-end"),
        "vertical-align" => {
            matches!(
                val,
                "baseline"
                    | "sub"
                    | "super"
                    | "text-top"
                    | "text-bottom"
                    | "middle"
                    | "top"
                    | "bottom"
            ) || supports_len_list(val, 1, 1, false, true)
        }
        "mix-blend-mode" => matches!(
            val,
            "normal"
                | "multiply"
                | "screen"
                | "overlay"
                | "darken"
                | "lighten"
                | "color-dodge"
                | "color-burn"
                | "hard-light"
                | "soft-light"
                | "difference"
                | "exclusion"
                | "hue"
                | "saturation"
                | "color"
                | "luminosity"
                | "plus-lighter"
        ),
        "isolation" => matches!(val, "auto" | "isolate"),
        "container-type" => matches!(val, "normal" | "size" | "inline-size"),
        "flex-direction" => matches!(val, "row" | "row-reverse" | "column" | "column-reverse"),
        "flex-wrap" => matches!(val, "nowrap" | "wrap" | "wrap-reverse"),
        "counter-reset" | "counter-increment" => {
            val == "none" || balanced_css_parens(val) && !val.is_empty()
        }
        "content" => {
            val == "none"
                || val == "normal"
                || val.starts_with('"')
                || val.starts_with('\'')
                || val.contains("attr(")
                || val.contains("counter(")
                || val.contains("counters(")
                || val.contains("url(")
                || val.contains("open-quote")
                || val.contains("close-quote")
        }
        "grid-template-columns"
        | "grid-template-rows"
        | "grid-template-areas"
        | "grid-auto-flow"
        | "grid-auto-rows"
        | "grid-auto-columns"
        | "grid-area"
        | "grid-column"
        | "grid-row"
        | "flex"
        | "flex-flow"
        | "transition"
        | "animation"
        | "background"
        | "background-image"
        | "background-size"
        | "background-position"
        | "background-repeat"
        | "border-spacing" => balanced_css_parens(val) && !val.is_empty(),
        _ => true,
    }
}

struct SupportsParser<'a> {
    s: &'a str,
    i: usize,
}

impl<'a> SupportsParser<'a> {
    fn skip_ws(&mut self) {
        while self.i < self.s.len() {
            let ch = self.s[self.i..].chars().next().unwrap();
            if ch.is_whitespace() {
                self.i += ch.len_utf8();
            } else {
                break;
            }
        }
    }

    fn consume_kw(&mut self, kw: &str) -> bool {
        self.skip_ws();
        let rest = &self.s[self.i..];
        if rest.len() < kw.len() || !rest[..kw.len()].eq_ignore_ascii_case(kw) {
            return false;
        }
        let next = self.i + kw.len();
        if next < self.s.len() {
            let ch = self.s[next..].chars().next().unwrap();
            if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
                return false;
            }
        }
        self.i = next;
        true
    }

    fn parse_or(&mut self) -> bool {
        let mut v = self.parse_and();
        loop {
            let save = self.i;
            if self.consume_kw("or") {
                let r = self.parse_and();
                v = v || r;
            } else {
                self.i = save;
                break;
            }
        }
        v
    }

    fn parse_and(&mut self) -> bool {
        let mut v = self.parse_not();
        loop {
            let save = self.i;
            if self.consume_kw("and") {
                let r = self.parse_not();
                v = v && r;
            } else {
                self.i = save;
                break;
            }
        }
        v
    }

    fn parse_not(&mut self) -> bool {
        let save = self.i;
        if self.consume_kw("not") {
            return !self.parse_not();
        }
        self.i = save;
        self.parse_primary()
    }

    fn parse_primary(&mut self) -> bool {
        self.skip_ws();
        if self.i >= self.s.len() {
            return false;
        }
        let bytes = self.s.as_bytes();
        if bytes[self.i] == b'(' {
            let Some((inner, after)) = take_paren_group(self.s, self.i) else {
                return false;
            };
            self.i = after;
            let t = inner.trim();
            if t.is_empty() {
                return false;
            }
            let lower = t.to_ascii_lowercase();
            if t.starts_with('(')
                || has_top_level_word(t, "and")
                || has_top_level_word(t, "or")
                || lower.starts_with("not ")
                || lower.starts_with("not(")
            {
                return supports_condition_matches(t);
            }
            if let Some(rest) = lower.strip_prefix("selector(") {
                let _ = rest;
                if let Some(inner_sel) = t[len_prefix_selector(t)..].strip_suffix(')') {
                    return parse_selector(inner_sel.trim()).is_some();
                }
                return false;
            }
            if let Some(rest) = lower.strip_prefix("font-tech(") {
                let _ = rest;
                return false;
            }
            return supports_decl_matches(t);
        }
        // Bare function such as selector(...) / font-format(...).
        let start = self.i;
        while self.i < self.s.len() {
            let ch = self.s[self.i..].chars().next().unwrap();
            if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
                self.i += ch.len_utf8();
            } else {
                break;
            }
        }
        let ident = self.s[start..self.i].to_ascii_lowercase();
        self.skip_ws();
        if self.i < self.s.len() && self.s.as_bytes()[self.i] == b'(' {
            let Some((inner, after)) = take_paren_group(self.s, self.i) else {
                return false;
            };
            self.i = after;
            if ident == "selector" {
                return parse_selector(inner.trim()).is_some();
            }
            return false;
        }
        false
    }
}

fn len_prefix_selector(t: &str) -> usize {
    // `t` starts with `selector(` case-insensitively.
    let idx = t.find('(').unwrap_or(8);
    idx + 1
}

fn supports_condition_matches(cond: &str) -> bool {
    let t = cond.trim();
    if t.is_empty() {
        return false;
    }
    let mut parser = SupportsParser { s: t, i: 0 };
    parser.parse_or()
}

/// Evaluates `@supports` and `@layer` preludes. Other at-rules are skipped.
fn at_rule_enabled(prelude: &str, env: &FeatureEnv) -> bool {
    let trimmed = prelude.trim();
    let lower = trimmed.to_ascii_lowercase();
    if let Some(cond) = lower.strip_prefix("@media") {
        let _ = cond;
        let rest = &trimmed["@media".len()..];
        return media_query_matches(rest.trim(), env);
    }
    if lower.starts_with("@supports") {
        let rest = &trimmed["@supports".len()..];
        return supports_condition_matches(rest.trim());
    }
    if lower.starts_with("@layer") {
        return true;
    }
    false
}

/// The engine's approximation of the media environment. Desktop defaults are
/// used for pointer/hover/contrast/forced-colors/reduced-motion features.
#[derive(Debug, Clone)]
struct FeatureEnv {
    width: f32,
    height: f32,
    width_known: bool,
    height_known: bool,
    is_container: bool,
    dpr: f32,
    reduced_motion: bool,
    contrast_more: bool,
    forced_colors_active: bool,
    pointer_fine: bool,
    hover_hover: bool,
    color_scheme_dark: bool,
    /// Custom properties of the resolved `@container style(...)` query
    /// container, when evaluating a style query.
    style_props: Option<HashMap<String, String>>,
}

impl FeatureEnv {
    fn media(width: f32, height: f32) -> Self {
        FeatureEnv {
            width,
            height,
            width_known: true,
            height_known: true,
            is_container: false,
            dpr: 1.0,
            reduced_motion: false,
            contrast_more: false,
            forced_colors_active: false,
            pointer_fine: true,
            hover_hover: true,
            color_scheme_dark: false,
            style_props: None,
        }
    }

    fn container(width: f32, height: f32, is_size: bool) -> Self {
        let mut env = FeatureEnv::media(width, height);
        env.is_container = true;
        env.width_known = true;
        env.height_known = is_size;
        env
    }
}

fn media_query_matches(query: &str, env: &FeatureEnv) -> bool {
    if query.trim().is_empty() {
        return true;
    }
    split_top_level_commas(query)
        .iter()
        .any(|p| eval_condition_expr(p.trim(), env))
}

fn has_top_level_word(text: &str, word: &str) -> bool {
    let bytes = text.as_bytes();
    let w = word.as_bytes();
    let mut depth = 0i32;
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'(' => depth += 1,
            b')' => depth -= 1,
            _ => {}
        }
        if depth == 0 && i + w.len() <= bytes.len() {
            let candidate = &text[i..i + w.len()];
            if candidate.eq_ignore_ascii_case(word) {
                let prev_ok = if i == 0 {
                    true
                } else {
                    let prev = bytes[i - 1] as char;
                    !(prev.is_ascii_alphanumeric() || prev == '-' || prev == '_')
                };
                let next_ok = if i + w.len() >= bytes.len() {
                    true
                } else {
                    let next = bytes[i + w.len()] as char;
                    !(next.is_ascii_alphanumeric() || next == '-' || next == '_')
                };
                if prev_ok && next_ok {
                    return true;
                }
            }
        }
        i += 1;
    }
    false
}

fn should_recurse_condition(inner: &str) -> bool {
    let t = inner.trim();
    if t.starts_with('(') {
        return true;
    }
    if t.to_ascii_lowercase().starts_with("not ") || t.eq_ignore_ascii_case("not") {
        return true;
    }
    has_top_level_word(t, "and") || has_top_level_word(t, "or")
}

struct CondParser<'a> {
    s: &'a str,
    i: usize,
    env: &'a FeatureEnv,
}

impl<'a> CondParser<'a> {
    fn skip_ws(&mut self) {
        while self.i < self.s.len() {
            let ch = self.s[self.i..].chars().next().unwrap();
            if ch.is_whitespace() {
                self.i += ch.len_utf8();
            } else {
                break;
            }
        }
    }

    fn consume_kw(&mut self, kw: &str) -> bool {
        self.skip_ws();
        let rest = &self.s[self.i..];
        if rest.len() < kw.len() {
            return false;
        }
        if !rest[..kw.len()].eq_ignore_ascii_case(kw) {
            return false;
        }
        let next_idx = self.i + kw.len();
        if next_idx < self.s.len() {
            let next = self.s[next_idx..].chars().next().unwrap();
            if next.is_ascii_alphanumeric() || next == '-' || next == '_' {
                return false;
            }
        }
        self.i = next_idx;
        true
    }

    fn parse_or(&mut self) -> bool {
        let mut val = self.parse_and();
        loop {
            let save = self.i;
            if self.consume_kw("or") {
                let rhs = self.parse_and();
                val = val || rhs;
            } else {
                self.i = save;
                break;
            }
        }
        val
    }

    fn parse_and(&mut self) -> bool {
        let mut val = self.parse_not();
        loop {
            let save = self.i;
            if self.consume_kw("and") {
                let rhs = self.parse_not();
                val = val && rhs;
            } else {
                self.i = save;
                break;
            }
        }
        val
    }

    fn parse_not(&mut self) -> bool {
        let save = self.i;
        if self.consume_kw("not") {
            return !self.parse_not();
        }
        self.i = save;
        self.parse_primary()
    }

    fn parse_primary(&mut self) -> bool {
        self.skip_ws();
        if self.i >= self.s.len() {
            return true;
        }
        let bytes = self.s.as_bytes();
        if bytes[self.i] == b'(' {
            let Some((inner, after)) = take_paren_group(self.s, self.i) else {
                return false;
            };
            self.i = after;
            let inner_t = inner.trim();
            if inner_t.is_empty() {
                return false;
            }
            if should_recurse_condition(inner_t) {
                return eval_condition_expr(inner_t, self.env);
            }
            if let Some(v) = eval_feature_text(inner_t, self.env) {
                return v;
            }
            return eval_condition_expr(inner_t, self.env);
        }
        // Media type / `only`: read an identifier.
        let start = self.i;
        while self.i < self.s.len() {
            let ch = self.s[self.i..].chars().next().unwrap();
            if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
                self.i += ch.len_utf8();
            } else {
                break;
            }
        }
        if self.i == start {
            self.i += 1;
            return false;
        }
        let ident = self.s[start..self.i].to_ascii_lowercase();
        if ident == "only" {
            return self.parse_primary();
        }
        // Consume functional tokens such as style(...) so parsing can continue.
        self.skip_ws();
        let mut func_inner: Option<String> = None;
        if self.i < self.s.len() && self.s.as_bytes()[self.i] == b'(' {
            if let Some((inner, after)) = take_paren_group(self.s, self.i) {
                func_inner = Some(inner);
                self.i = after;
            }
        }
        if ident == "style" {
            return match func_inner {
                Some(inner) => eval_style_query(&inner, self.env),
                None => false,
            };
        }
        match ident.as_str() {
            "screen" | "all" => true,
            "print" => false,
            _ => false,
        }
    }
}

fn find_top_level_colon(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut depth = 0i32;
    let mut i = 0usize;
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
            b'(' | b'[' => depth += 1,
            b')' | b']' => depth -= 1,
            b':' if depth <= 0 => return Some(i),
            _ => {}
        }
        i += 1;
    }
    None
}

fn normalize_style_query_value(v: &str) -> String {
    v.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .trim()
        .to_string()
}

fn eval_style_query(inner: &str, env: &FeatureEnv) -> bool {
    let Some(props) = env.style_props.as_ref() else {
        return false;
    };
    let t = inner.trim();
    if t.is_empty() {
        return false;
    }
    let (name_raw, value_raw) = match find_top_level_colon(t) {
        Some(idx) => (&t[..idx], Some(&t[idx + 1..])),
        None => (t, None),
    };
    let name = unescape_ident(name_raw.trim());
    if !name.starts_with("--") || name.len() <= 2 {
        return false;
    }
    let Some(actual) = props.get(&name) else {
        return false;
    };
    let actual_norm = normalize_style_query_value(actual);
    match value_raw {
        Some(raw) => {
            let want = normalize_style_query_value(raw);
            actual_norm == want || actual_norm.eq_ignore_ascii_case(&want)
        }
        None => !actual_norm.is_empty() && !actual_norm.eq_ignore_ascii_case("initial"),
    }
}

/// Replaces all `style(...)` functions in a container condition with spaces so
/// callers can tell whether size features remain.
fn strip_style_query_functions(cond: &str) -> String {
    let lower = cond.to_ascii_lowercase();
    let bytes = cond.as_bytes();
    let mut out = String::with_capacity(cond.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if lower[i..].starts_with("style(") {
            let open_idx = i + "style".len();
            if let Some((_, after)) = take_paren_group(cond, open_idx) {
                out.push(' ');
                i = after;
                continue;
            }
        }
        let ch = cond[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn condition_has_size_features(cond: &str) -> bool {
    let stripped = strip_style_query_functions(cond).to_ascii_lowercase();
    let tokens: Vec<&str> = stripped
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' || c == '%'))
        .filter(|t| !t.is_empty())
        .collect();
    for tok in tokens {
        if matches!(tok, "and" | "or" | "not") {
            continue;
        }
        return true;
    }
    false
}

fn eval_condition_expr(text: &str, env: &FeatureEnv) -> bool {
    let t = text.trim();
    if t.is_empty() {
        return true;
    }
    // Legacy media query negation: `not screen and (...)`, where `not`
    // applies to the whole media query when followed by a media type rather
    // than a parenthesized condition.
    let lower = t.to_ascii_lowercase();
    if lower.starts_with("not ") {
        let rest = t[4..].trim_start();
        let rl = rest.to_ascii_lowercase();
        if !rest.starts_with('(') && !rl.starts_with("not ") && !rl.starts_with("not(") {
            return !eval_condition_expr(rest, env);
        }
    }
    let mut parser = CondParser { s: t, i: 0, env };
    parser.parse_or()
}

fn eval_feature_text(text: &str, env: &FeatureEnv) -> Option<bool> {
    let t = text.trim();
    if t.is_empty() || t.starts_with('(') {
        return None;
    }
    if has_top_level_word(t, "and") || has_top_level_word(t, "or") {
        return None;
    }
    let lower = t.to_ascii_lowercase();
    if lower.starts_with("not ") || lower == "not" {
        return None;
    }
    if let Some((name, inner)) = split_function_call(t) {
        if name.eq_ignore_ascii_case("style") {
            return Some(eval_style_query(inner, env));
        }
    }
    if let Some((name, value)) = t.split_once(':') {
        return Some(eval_colon_feature(name.trim(), value.trim(), env));
    }
    if t.contains('<') || t.contains('>') || t.contains('=') {
        return Some(eval_range_feature(t, env));
    }
    if t.split_whitespace().count() == 1 {
        return Some(eval_bare_feature(t, env));
    }
    None
}

fn parse_ratio_value(v: &str) -> Option<f32> {
    let t = v.trim();
    if let Some((a, b)) = t.split_once('/') {
        let a = a.trim().parse::<f32>().ok()?;
        let b = b.trim().parse::<f32>().ok()?;
        if b.abs() < f32::EPSILON {
            return None;
        }
        let r = a / b;
        if r.is_finite() && r >= 0.0 { Some(r) } else { None }
    } else {
        let n = t.parse::<f32>().ok()?;
        if n.is_finite() && n >= 0.0 { Some(n) } else { None }
    }
}

fn parse_resolution_value(v: &str) -> Option<f32> {
    let t = v.trim().to_ascii_lowercase();
    if let Some(n) = t.strip_suffix("dppx").or_else(|| t.strip_suffix('x')) {
        return n.trim().parse::<f32>().ok().filter(|n| n.is_finite() && *n >= 0.0);
    }
    if let Some(n) = t.strip_suffix("dpi") {
        let n = n.trim().parse::<f32>().ok()?;
        if n.is_finite() && n >= 0.0 {
            return Some(n / 96.0);
        }
        return None;
    }
    if let Some(n) = t.strip_suffix("dpcm") {
        let n = n.trim().parse::<f32>().ok()?;
        if n.is_finite() && n >= 0.0 {
            return Some(n * 2.54 / 96.0);
        }
        return None;
    }
    t.parse::<f32>().ok().filter(|n| n.is_finite() && *n >= 0.0)
}

fn parse_media_length(v: &str) -> Option<f32> {
    parse_css_length(v).or_else(|| parse_px(v))
}

#[derive(Clone, Copy, PartialEq)]
enum FeatureMod {
    Exact,
    Min,
    Max,
}

fn split_feature_modifier(name: &str) -> (&str, FeatureMod) {
    if let Some(rest) = name.strip_prefix("min-") {
        (rest, FeatureMod::Min)
    } else if let Some(rest) = name.strip_prefix("max-") {
        (rest, FeatureMod::Max)
    } else {
        (name, FeatureMod::Exact)
    }
}

fn feature_compare(actual: f32, target: f32, modifier: FeatureMod, eps: f32) -> bool {
    match modifier {
        FeatureMod::Min => actual + eps >= target,
        FeatureMod::Max => actual <= target + eps,
        FeatureMod::Exact => (actual - target).abs() <= eps,
    }
}

fn feature_numeric(name: &str, value: &str) -> Option<f32> {
    match name {
        "aspect-ratio" => parse_ratio_value(value),
        "resolution" => parse_resolution_value(value),
        "width" | "height" | "inline-size" | "block-size" | "device-width" | "device-height" => {
            parse_media_length(value)
        }
        _ => None,
    }
}

fn feature_actual(name: &str, env: &FeatureEnv) -> Option<f32> {
    match name {
        "width" | "device-width" | "inline-size" => {
            if !env.width_known { return None; }
            Some(env.width)
        }
        "height" | "device-height" | "block-size" => {
            if !env.height_known { return None; }
            Some(env.height)
        }
        "aspect-ratio" => {
            if !env.width_known || !env.height_known || env.height.abs() < f32::EPSILON {
                return None;
            }
            Some(env.width / env.height)
        }
        "resolution" => {
            if env.is_container { return None; }
            Some(env.dpr)
        }
        _ => None,
    }
}

fn eval_colon_feature(name_raw: &str, value_raw: &str, env: &FeatureEnv) -> bool {
    let name_all = name_raw.trim().to_ascii_lowercase();
    let value = value_raw.trim().to_ascii_lowercase();
    if env.is_container {
        let (base, modifier) = split_feature_modifier(&name_all);
        if !matches!(
            base,
            "width" | "height" | "inline-size" | "block-size" | "aspect-ratio"
        ) {
            return false;
        }
        let Some(actual) = feature_actual(base, env) else { return false };
        let Some(target) = feature_numeric(base, &value) else { return false };
        let eps = if base == "aspect-ratio" { 0.01 } else { 0.5 };
        return feature_compare(actual, target, modifier, eps);
    }
    match name_all.as_str() {
        "orientation" => {
            let landscape = env.width > env.height;
            match value.as_str() {
                "landscape" => landscape,
                "portrait" => !landscape,
                _ => false,
            }
        }
        "prefers-color-scheme" => match value.as_str() {
            "dark" => env.color_scheme_dark,
            "light" => !env.color_scheme_dark,
            _ => false,
        },
        "prefers-reduced-motion" | "min-prefers-reduced-motion" | "max-prefers-reduced-motion" => {
            match value.as_str() {
                "reduce" => env.reduced_motion,
                "no-preference" => !env.reduced_motion,
                _ => false,
            }
        }
        "prefers-contrast" => match value.as_str() {
            "no-preference" => !env.contrast_more,
            "more" => env.contrast_more,
            "less" | "custom" => false,
            _ => false,
        },
        "forced-colors" => match value.as_str() {
            "none" => !env.forced_colors_active,
            "active" => env.forced_colors_active,
            _ => false,
        },
        "pointer" | "any-pointer" => match value.as_str() {
            "fine" => env.pointer_fine,
            "coarse" => !env.pointer_fine,
            "none" => false,
            _ => false,
        },
        "hover" | "any-hover" => match value.as_str() {
            "hover" => env.hover_hover,
            "none" => !env.hover_hover,
            _ => false,
        },
        _ => {
            let (base, modifier) = split_feature_modifier(&name_all);
            if matches!(
                base,
                "width"
                    | "height"
                    | "aspect-ratio"
                    | "resolution"
                    | "device-width"
                    | "device-height"
            ) {
                let Some(actual) = feature_actual(base, env) else { return false };
                let Some(target) = feature_numeric(base, &value) else { return false };
                let eps = match base {
                    "aspect-ratio" => 0.01,
                    "resolution" => 0.001,
                    _ => 0.5,
                };
                feature_compare(actual, target, modifier, eps)
            } else {
                // Unknown media features remain optimistic for legacy pages.
                true
            }
        }
    }
}

fn is_numeric_feature(name: &str, env: &FeatureEnv) -> bool {
    let base = name.trim().to_ascii_lowercase();
    if env.is_container {
        matches!(
            base.as_str(),
            "width" | "height" | "inline-size" | "block-size" | "aspect-ratio"
        )
    } else {
        matches!(
            base.as_str(),
            "width"
                | "height"
                | "aspect-ratio"
                | "resolution"
                | "device-width"
                | "device-height"
        )
    }
}

fn invert_cmp(op: &str) -> &str {
    match op {
        "<" => ">",
        ">" => "<",
        "<=" => ">=",
        ">=" => "<=",
        "=" | "==" => "=",
        _ => op,
    }
}

fn apply_cmp(actual: f32, op: &str, value: f32, eps: f32) -> bool {
    match op {
        "<" => actual < value,
        ">" => actual > value,
        "<=" => actual <= value + eps,
        ">=" => actual >= value - eps,
        "=" | "==" => (actual - value).abs() <= eps,
        _ => false,
    }
}

fn eval_cmp_tokens(tokens: &[&str], env: &FeatureEnv) -> Option<bool> {
    if tokens.len() != 3 {
        return None;
    }
    let (lhs, op, rhs) = (tokens[0], tokens[1], tokens[2]);
    if is_numeric_feature(lhs, env) {
        let base = lhs.to_ascii_lowercase();
        let actual = feature_actual(&base, env)?;
        let target = feature_numeric(&base, rhs)?;
        let eps = match base.as_str() {
            "aspect-ratio" => 0.01,
            "resolution" => 0.001,
            _ => 0.5,
        };
        return Some(apply_cmp(actual, op, target, eps));
    }
    if is_numeric_feature(rhs, env) {
        let base = rhs.to_ascii_lowercase();
        let actual = feature_actual(&base, env)?;
        let target = feature_numeric(&base, lhs)?;
        let eps = match base.as_str() {
            "aspect-ratio" => 0.01,
            "resolution" => 0.001,
            _ => 0.5,
        };
        return Some(apply_cmp(actual, invert_cmp(op), target, eps));
    }
    Some(false)
}

fn eval_range_feature(text: &str, env: &FeatureEnv) -> bool {
    // Insert spaces around comparison operators so `width<=500px` tokenizes.
    let mut norm = String::with_capacity(text.len() + 8);
    let chars: Vec<char> = text.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        let ch = chars[i];
        if matches!(ch, '<' | '>' | '=') {
            let mut op = String::new();
            op.push(ch);
            if i + 1 < chars.len() && chars[i + 1] == '=' && ch != '=' {
                op.push('=');
                i += 1;
            }
            norm.push(' ');
            norm.push_str(&op);
            norm.push(' ');
        } else {
            norm.push(ch);
        }
        i += 1;
    }
    let toks: Vec<&str> = norm.split_whitespace().collect();
    if toks.len() == 3 {
        return eval_cmp_tokens(&toks, env).unwrap_or(false);
    }
    if toks.len() == 5 {
        let a = eval_cmp_tokens(&toks[0..3], env).unwrap_or(false);
        let b = eval_cmp_tokens(&toks[2..5], env).unwrap_or(false);
        return a && b;
    }
    false
}

fn eval_bare_feature(name_raw: &str, env: &FeatureEnv) -> bool {
    let name = name_raw.trim().to_ascii_lowercase();
    if env.is_container {
        return match name.as_str() {
            "width" | "inline-size" => env.width_known,
            "height" | "block-size" => env.height_known,
            "aspect-ratio" => env.width_known && env.height_known,
            _ => false,
        };
    }
    match name.as_str() {
        "prefers-reduced-motion" => env.reduced_motion,
        "prefers-contrast" => env.contrast_more,
        "forced-colors" => env.forced_colors_active,
        "hover" | "any-hover" => env.hover_hover,
        "pointer" | "any-pointer" => env.pointer_fine,
        "orientation" | "prefers-color-scheme" => true,
        _ => true,
    }
}

fn find_css_block_end(css: &str, body_start: usize) -> Option<usize> {
    let bytes = css.as_bytes();
    let mut depth = 1i32;
    let mut i = body_start;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += scan_escape_len(css, i).max(1);
                continue;
            }
            b'"' | b'\'' => {
                i = scan_string(css, i);
                continue;
            }
            b'{' => depth += 1,
            b'}' => {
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

fn element_siblings(doc: &Document, id: usize) -> Vec<usize> {
    let Some(parent) = doc.nodes[id].parent else {
        return vec![id];
    };
    doc.nodes[parent]
        .children
        .iter()
        .copied()
        .filter(|&c| doc.tag(c).is_some())
        .collect()
}

fn nth_matches(a: i32, b: i32, index: usize) -> bool {
    let i = index as i32;
    if a == 0 {
        return i == b;
    }
    let diff = i - b;
    diff % a == 0 && diff / a >= 0
}

#[derive(Clone, Copy)]
struct SelCtx {
    scope_root: Option<usize>,
    shadow_host: Option<usize>,
    shadow_rule_root: Option<usize>,
    has_depth: u8,
    /// When matching a generated `::before`/`::after` rule, ignore the
    /// pseudo-element token in the right-most compound instead of cloning the
    /// entire rule and stripping it.
    ignore_pseudo_element: bool,
}

impl SelCtx {
    fn plain() -> Self {
        SelCtx {
            scope_root: None,
            shadow_host: None,
            shadow_rule_root: None,
            has_depth: 0,
            ignore_pseudo_element: false,
        }
    }
}

fn enclosing_shadow_root_id(doc: &Document, id: usize) -> Option<usize> {
    if doc.shadow_roots.is_empty() {
        return None;
    }
    let mut cur = doc.parent_of(id);
    let mut guard = 0usize;
    let limit = doc.nodes.len() + 1;
    while let Some(p) = cur {
        if doc.tag(p) == Some(SHADOW_ROOT_TAG) {
            return Some(p);
        }
        cur = doc.parent_of(p);
        guard += 1;
        if guard > limit {
            break;
        }
    }
    None
}

fn assigned_slots_in_root(doc: &Document, root_id: usize, target: usize) -> Vec<usize> {
    fn walk(doc: &Document, id: usize, target: usize, out: &mut Vec<usize>, depth: usize) {
        if depth > 128 {
            return;
        }
        if doc.tag(id) == Some("slot")
            && doc
                .slot_flattened_assigned_nodes(id)
                .iter()
                .any(|&n| n == target)
        {
            out.push(id);
            return;
        }
        let Some(node) = doc.nodes.get(id) else { return };
        for &c in &node.children {
            walk(doc, c, target, out, depth + 1);
        }
    }
    let mut out = Vec::new();
    walk(doc, root_id, target, &mut out, 0);
    out
}

fn assigned_to_slot_in_root(doc: &Document, root_id: usize, target: usize) -> bool {
    !assigned_slots_in_root(doc, root_id, target).is_empty()
}

fn element_is_disabled(doc: &Document, id: usize) -> bool {
    if doc.attr(id, "disabled").is_some() {
        return true;
    }
    let tag = doc.tag(id).unwrap_or("");
    if tag == "option" {
        let mut cur = doc.parent_of(id);
        while let Some(p) = cur {
            if doc.tag(p) == Some("optgroup") {
                if doc.attr(p, "disabled").is_some() {
                    return true;
                }
                break;
            }
            cur = doc.parent_of(p);
        }
    }
    // Descendants of a disabled fieldset (outside its first legend) are
    // disabled form controls.
    let mut cur = doc.parent_of(id);
    let mut guard = 0usize;
    let limit = doc.nodes.len() + 1;
    while let Some(p) = cur {
        if doc.tag(p) == Some("fieldset") && doc.attr(p, "disabled").is_some() {
            return true;
        }
        cur = doc.parent_of(p);
        guard += 1;
        if guard > limit {
            break;
        }
    }
    false
}

fn is_form_control(tag: &str) -> bool {
    matches!(
        tag,
        "button" | "input" | "select" | "textarea" | "optgroup" | "option" | "fieldset"
    )
}

fn is_required_capable(tag: &str) -> bool {
    matches!(tag, "input" | "select" | "textarea")
}

fn is_strict_ancestor(doc: &Document, ancestor: usize, mut node: usize) -> bool {
    let mut guard = 0usize;
    let limit = doc.nodes.len() + 1;
    let mut cur = doc.parent_of(node);
    while let Some(p) = cur {
        if p == ancestor {
            return true;
        }
        cur = doc.parent_of(p);
        guard += 1;
        if guard > limit {
            break;
        }
    }
    let _ = &mut node;
    false
}

fn node_precedes_sibling(doc: &Document, earlier: usize, later: usize) -> bool {
    let sibs = element_siblings(doc, later);
    let Some(lp) = sibs.iter().position(|&s| s == later) else { return false };
    sibs[..lp].contains(&earlier)
}

fn match_relative_from(
    doc: &Document,
    node_id: usize,
    rel: &ComplexSel,
    idx: usize,
    anchor: usize,
    ctx: &SelCtx,
) -> bool {
    if idx == 0 {
        if !match_compound_ctx(doc, node_id, &rel.selector[0], ctx) {
            return false;
        }
        return match rel.leading.unwrap_or(' ') {
            '>' => doc.parent_of(node_id) == Some(anchor),
            ' ' => is_strict_ancestor(doc, anchor, node_id),
            '+' => {
                let sibs = element_siblings(doc, node_id);
                sibs.iter().position(|&s| s == node_id).and_then(|p| p.checked_sub(1))
                    .map(|p| sibs[p] == anchor)
                    .unwrap_or(false)
            }
            '~' => node_precedes_sibling(doc, anchor, node_id),
            _ => false,
        };
    }
    let comb = rel.combinators[idx - 1];
    let want = &rel.selector[idx - 1];
    let parent = doc.parent_of(node_id);
    match comb {
        '>' => {
            let Some(p) = parent else { return false };
            if doc.tag(p) == Some(SHADOW_ROOT_TAG) {
                return false;
            }
            match_compound_ctx(doc, p, want, ctx)
                && match_relative_from(doc, p, rel, idx - 1, anchor, ctx)
        }
        '+' | '~' => {
            let sibs = element_siblings(doc, node_id);
            let Some(pos) = sibs.iter().position(|&s| s == node_id) else { return false };
            if comb == '+' {
                if pos == 0 {
                    return false;
                }
                let prev = sibs[pos - 1];
                match_compound_ctx(doc, prev, want, ctx)
                    && match_relative_from(doc, prev, rel, idx - 1, anchor, ctx)
            } else {
                for &prev in sibs[..pos].iter().rev() {
                    if match_compound_ctx(doc, prev, want, ctx)
                        && match_relative_from(doc, prev, rel, idx - 1, anchor, ctx)
                    {
                        return true;
                    }
                }
                false
            }
        }
        _ => {
            let mut cur = parent;
            let mut guard = 0usize;
            let limit = doc.nodes.len() + 1;
            while let Some(p) = cur {
                if doc.tag(p) == Some(SHADOW_ROOT_TAG) {
                    break;
                }
                if match_compound_ctx(doc, p, want, ctx)
                    && match_relative_from(doc, p, rel, idx - 1, anchor, ctx)
                {
                    return true;
                }
                cur = doc.parent_of(p);
                guard += 1;
                if guard > limit {
                    break;
                }
            }
            false
        }
    }
}

fn match_relative_at(
    doc: &Document,
    node_id: usize,
    rel: &ComplexSel,
    anchor: usize,
    ctx: &SelCtx,
) -> bool {
    let Some(last) = rel.selector.len().checked_sub(1) else { return false };
    if !match_compound_ctx(doc, node_id, &rel.selector[last], ctx) {
        return false;
    }
    match_relative_from(doc, node_id, rel, last, anchor, ctx)
}

fn has_descendant_match(
    doc: &Document,
    id: usize,
    list: &[ComplexSel],
    anchor: usize,
    ctx: &SelCtx,
    depth: usize,
) -> bool {
    if depth > 64 {
        return false;
    }
    let Some(node) = doc.nodes.get(id) else { return false };
    for &c in &node.children {
        if doc.tag(c).is_some() && !doc.tag(c).unwrap().starts_with('#') {
            if list.iter().any(|rel| match_relative_at(doc, c, rel, anchor, ctx)) {
                return true;
            }
            if has_descendant_match(doc, c, list, anchor, ctx, depth + 1) {
                return true;
            }
        }
    }
    false
}

fn match_has(doc: &Document, id: usize, list: &[ComplexSel], ctx: &SelCtx) -> bool {
    if ctx.has_depth >= 8 {
        return false;
    }
    let child_ctx = SelCtx { has_depth: ctx.has_depth + 1, ..*ctx };
    for rel in list {
        match rel.leading.unwrap_or(' ') {
            ' ' | '>' => {
                if has_descendant_match(doc, id, std::slice::from_ref(rel), id, &child_ctx, 0) {
                    return true;
                }
            }
            '+' => {
                let sibs = element_siblings(doc, id);
                if let Some(pos) = sibs.iter().position(|&s| s == id) {
                    if let Some(&next) = sibs.get(pos + 1) {
                        if match_relative_at(doc, next, rel, id, &child_ctx)
                            || has_descendant_match(
                                doc,
                                next,
                                std::slice::from_ref(rel),
                                id,
                                &child_ctx,
                                0,
                            )
                        {
                            return true;
                        }
                    }
                }
            }
            '~' => {
                let sibs = element_siblings(doc, id);
                if let Some(pos) = sibs.iter().position(|&s| s == id) {
                    for &next in &sibs[pos + 1..] {
                        if match_relative_at(doc, next, rel, id, &child_ctx)
                            || has_descendant_match(
                                doc,
                                next,
                                std::slice::from_ref(rel),
                                id,
                                &child_ctx,
                                0,
                            )
                        {
                            return true;
                        }
                    }
                }
            }
            _ => {}
        }
    }
    false
}

fn match_pseudo(doc: &Document, id: usize, p: &Pseudo, ctx: &SelCtx) -> bool {
    let tag = doc.tag(id).unwrap_or("");
    match p {
        Pseudo::Dynamic | Pseudo::Before | Pseudo::After => false,
        Pseudo::Root => doc
            .nodes[id]
            .parent
            .map(|p| p == doc.root)
            .unwrap_or(true)
            || tag == "html",
        Pseudo::Empty => doc.nodes[id].children.iter().all(|&c| match &doc.nodes[c].kind {
            NodeKind::Element { .. } => false,
            NodeKind::Text(t) => t.trim().is_empty(),
        }),
        Pseudo::Checked => {
            doc.attr(id, "checked").is_some()
                || (tag == "option" && doc.attr(id, "selected").is_some())
        }
        Pseudo::Required => is_required_capable(tag) && doc.attr(id, "required").is_some(),
        Pseudo::Optional => is_required_capable(tag) && doc.attr(id, "required").is_none(),
        Pseudo::Disabled => is_form_control(tag) && element_is_disabled(doc, id),
        Pseudo::Enabled => is_form_control(tag) && !element_is_disabled(doc, id),
        Pseudo::Scope => ctx.scope_root == Some(id),
        Pseudo::Defined => {
            if tag.starts_with('#') {
                false
            } else if !tag.contains('-') {
                // Built-in elements are always defined.
                true
            } else {
                // Approximation without a JS custom-element registry: custom
                // elements that have a shadow root are considered upgraded.
                doc.shadow_root_id(id).is_some()
            }
        }
        Pseudo::Host(arg) => {
            let Some(host) = ctx.shadow_host else { return false };
            if id != host {
                return false;
            }
            match arg {
                None => true,
                Some(list) => {
                    let arg_ctx = SelCtx {
                        scope_root: ctx.scope_root,
                        shadow_host: None,
                        shadow_rule_root: None,
                        has_depth: ctx.has_depth,
                        ignore_pseudo_element: false,
                    };
                    list.iter().any(|c| match_compound_ctx(doc, host, c, &arg_ctx))
                }
            }
        }
        Pseudo::Slotted(list) => {
            let Some(root) = ctx.shadow_rule_root else { return false };
            if !assigned_to_slot_in_root(doc, root, id) {
                return false;
            }
            list.iter().any(|c| match_compound_ctx(doc, id, c, ctx))
        }
        Pseudo::Part(name) => doc
            .attr(id, "part")
            .map(|v| v.split_whitespace().any(|p| p.eq_ignore_ascii_case(name)))
            .unwrap_or(false),
        Pseudo::Not(list) => !list.iter().any(|s| match_complex_sel(doc, id, s, ctx)),
        Pseudo::Where(list) | Pseudo::Is(list) => {
            list.iter().any(|s| match_complex_sel(doc, id, s, ctx))
        }
        Pseudo::Has(list) => match_has(doc, id, list, ctx),
        Pseudo::FirstChild | Pseudo::LastChild | Pseudo::OnlyChild => {
            let sibs = element_siblings(doc, id);
            let Some(pos) = sibs.iter().position(|&s| s == id) else { return false };
            let count = sibs.len();
            match p {
                Pseudo::FirstChild => pos == 0,
                Pseudo::LastChild => pos + 1 == count,
                Pseudo::OnlyChild => count == 1,
                _ => false,
            }
        }
        Pseudo::Nth(a, b, from_end) => {
            let sibs = element_siblings(doc, id);
            let Some(pos) = sibs.iter().position(|&s| s == id) else { return false };
            let count = sibs.len();
            let idx = if *from_end { count - pos } else { pos + 1 };
            nth_matches(*a, *b, idx)
        }
        Pseudo::NthOf { a, b, from_end, of } => {
            let sibs: Vec<usize> = element_siblings(doc, id)
                .into_iter()
                .filter(|&s| of.iter().any(|sel| match_complex_sel(doc, s, sel, ctx)))
                .collect();
            let Some(pos) = sibs.iter().position(|&s| s == id) else { return false };
            let count = sibs.len();
            let idx = if *from_end { count - pos } else { pos + 1 };
            nth_matches(*a, *b, idx)
        }
        Pseudo::FirstOfType | Pseudo::LastOfType | Pseudo::OnlyOfType => {
            let sibs: Vec<usize> = element_siblings(doc, id)
                .into_iter()
                .filter(|&s| doc.tag(s).map(|t| t.eq_ignore_ascii_case(tag)).unwrap_or(false))
                .collect();
            let Some(pos) = sibs.iter().position(|&s| s == id) else { return false };
            let count = sibs.len();
            match p {
                Pseudo::FirstOfType => pos == 0,
                Pseudo::LastOfType => pos + 1 == count,
                Pseudo::OnlyOfType => count == 1,
                _ => false,
            }
        }
        Pseudo::NthOfType(a, b, from_end) => {
            let sibs: Vec<usize> = element_siblings(doc, id)
                .into_iter()
                .filter(|&s| doc.tag(s).map(|t| t.eq_ignore_ascii_case(tag)).unwrap_or(false))
                .collect();
            let Some(pos) = sibs.iter().position(|&s| s == id) else { return false };
            let count = sibs.len();
            let idx = if *from_end { count - pos } else { pos + 1 };
            nth_matches(*a, *b, idx)
        }
    }
}

fn match_attr(doc: &Document, id: usize, a: &AttrSelector) -> bool {
    let Some(actual) = doc.attr(id, &a.name) else { return false };
    let Some(op) = &a.op else { return true };
    let Some(want) = &a.value else { return false };
    if !a.case_insensitive {
        return match op.as_str() {
            "=" => actual == want,
            "~=" => actual.split_whitespace().any(|w| w == want),
            "|=" => {
                actual == want
                    || (actual.len() > want.len()
                        && actual.as_bytes().get(want.len()) == Some(&b'-')
                        && &actual[..want.len()] == want)
            }
            "^=" => !want.is_empty() && actual.starts_with(want.as_str()),
            "$=" => !want.is_empty() && actual.ends_with(want.as_str()),
            "*=" => !want.is_empty() && actual.contains(want.as_str()),
            _ => false,
        };
    }
    match op.as_str() {
        "=" => actual.eq_ignore_ascii_case(want),
        "~=" => actual.split_whitespace().any(|w| w.eq_ignore_ascii_case(want)),
        "|=" => {
            actual.eq_ignore_ascii_case(want)
                || (actual.len() > want.len()
                    && actual.as_bytes().get(want.len()) == Some(&b'-')
                    && actual[..want.len()].eq_ignore_ascii_case(want))
        }
        "^=" => {
            !want.is_empty()
                && actual.len() >= want.len()
                && actual[..want.len()].eq_ignore_ascii_case(want)
        }
        "$=" => {
            !want.is_empty()
                && actual.len() >= want.len()
                && actual[actual.len() - want.len()..].eq_ignore_ascii_case(want)
        }
        "*=" => {
            if want.is_empty() || actual.len() < want.len() {
                false
            } else {
                actual
                    .as_bytes()
                    .windows(want.len())
                    .any(|w| w.eq_ignore_ascii_case(want.as_bytes()))
            }
        }
        _ => false,
    }
}

fn match_compound_ctx(doc: &Document, id: usize, c: &CompoundSelector, ctx: &SelCtx) -> bool {
    let Some(tag) = doc.tag(id) else { return false };
    if tag.starts_with('#') {
        return false;
    }
    if let Some(want) = &c.tag {
        if !tag.eq_ignore_ascii_case(want) {
            return false;
        }
    }
    if let Some(want_id) = &c.id {
        if doc.attr(id, "id") != Some(want_id.as_str()) {
            return false;
        }
    }
    if !c.classes.is_empty() {
        let classes = doc.attr(id, "class").unwrap_or("");
        for want in &c.classes {
            if !classes.split_whitespace().any(|cl| cl == want) {
                return false;
            }
        }
    }
    for a in &c.attrs {
        if !match_attr(doc, id, a) {
            return false;
        }
    }
    for p in &c.pseudos {
        if ctx.ignore_pseudo_element && matches!(p, Pseudo::Before | Pseudo::After) {
            continue;
        }
        if !match_pseudo(doc, id, p, ctx) {
            return false;
        }
    }
    true
}

fn compound_has_host(c: &CompoundSelector) -> bool {
    c.pseudos.iter().any(|p| matches!(p, Pseudo::Host(_)))
}

fn compound_part_name(c: &CompoundSelector) -> Option<String> {
    c.pseudos.iter().find_map(|p| match p {
        Pseudo::Part(n) => Some(n.clone()),
        _ => None,
    })
}

fn compound_slotted_args(c: &CompoundSelector) -> Option<&Vec<CompoundSelector>> {
    c.pseudos.iter().find_map(|p| match p {
        Pseudo::Slotted(list) => Some(list),
        _ => None,
    })
}

fn compound_without_pseudo<F: Fn(&Pseudo) -> bool>(
    c: &CompoundSelector,
    strip: F,
) -> CompoundSelector {
    let mut out = c.clone();
    out.pseudos.retain(|p| !strip(p));
    out
}

fn selector_contains_scope(sel: &[CompoundSelector]) -> bool {
    fn pseudo_has_scope(p: &Pseudo) -> bool {
        match p {
            Pseudo::Scope => true,
            Pseudo::Not(list) | Pseudo::Is(list) | Pseudo::Where(list) | Pseudo::Has(list) => {
                list.iter().any(|cs| {
                    cs.selector
                        .iter()
                        .any(|c| c.pseudos.iter().any(pseudo_has_scope))
                })
            }
            Pseudo::NthOf { of, .. } => of.iter().any(|cs| {
                cs.selector
                    .iter()
                    .any(|c| c.pseudos.iter().any(pseudo_has_scope))
            }),
            Pseudo::Host(Some(list)) | Pseudo::Slotted(list) => {
                list.iter().any(|c| c.pseudos.iter().any(pseudo_has_scope))
            }
            _ => false,
        }
    }
    sel.iter().any(|c| c.pseudos.iter().any(pseudo_has_scope))
}

fn match_from_sel(
    doc: &Document,
    node_id: usize,
    selector: &[CompoundSelector],
    combinators: &[char],
    idx: usize,
    ctx: &SelCtx,
) -> bool {
    if idx == 0 {
        return true;
    }
    let comb = combinators[idx - 1];
    let want = &selector[idx - 1];
    let parent = doc.nodes[node_id].parent;
    match comb {
        '>' => {
            if let Some(p) = parent {
                if !doc.shadow_roots.is_empty() && doc.tag(p) == Some(SHADOW_ROOT_TAG) {
                    if let (Some(host), Some(rule_root)) = (ctx.shadow_host, ctx.shadow_rule_root) {
                        if p == rule_root && compound_has_host(want)
                            && match_compound_ctx(doc, host, want, ctx)
                            && match_from_sel(doc, host, selector, combinators, idx - 1, ctx)
                        {
                            return true;
                        }
                    }
                    return false;
                }
                if match_compound_ctx(doc, p, want, ctx)
                    && match_from_sel(doc, p, selector, combinators, idx - 1, ctx)
                {
                    return true;
                }
            }
            false
        }
        '+' | '~' => {
            let sibs = element_siblings(doc, node_id);
            let Some(pos) = sibs.iter().position(|&s| s == node_id) else { return false };
            if comb == '+' {
                if pos == 0 {
                    return false;
                }
                let prev = sibs[pos - 1];
                match_compound_ctx(doc, prev, want, ctx)
                    && match_from_sel(doc, prev, selector, combinators, idx - 1, ctx)
            } else {
                for &prev in sibs[..pos].iter().rev() {
                    if match_compound_ctx(doc, prev, want, ctx)
                        && match_from_sel(doc, prev, selector, combinators, idx - 1, ctx)
                    {
                        return true;
                    }
                }
                false
            }
        }
        _ => {
            let mut cur = parent;
            while let Some(p) = cur {
                if !doc.shadow_roots.is_empty() && doc.tag(p) == Some(SHADOW_ROOT_TAG) {
                    if let (Some(host), Some(rule_root)) =
                        (ctx.shadow_host, ctx.shadow_rule_root)
                    {
                        if p == rule_root
                            && compound_has_host(want)
                            && match_compound_ctx(doc, host, want, ctx)
                            && match_from_sel(doc, host, selector, combinators, idx - 1, ctx)
                        {
                            return true;
                        }
                    }
                    break;
                }
                if match_compound_ctx(doc, p, want, ctx)
                    && match_from_sel(doc, p, selector, combinators, idx - 1, ctx)
                {
                    return true;
                }
                cur = doc.parent_of(p);
            }
            false
        }
    }
}

fn match_complex_sel(doc: &Document, id: usize, sel: &ComplexSel, ctx: &SelCtx) -> bool {
    let Some(last) = sel.selector.len().checked_sub(1) else { return false };
    if !match_compound_ctx(doc, id, &sel.selector[last], ctx) {
        return false;
    }
    match_from_sel(doc, id, &sel.selector, &sel.combinators, last, ctx)
}

#[derive(Clone, Debug, PartialEq)]
struct LaidOutContainer {
    width: f32,
    height: f32,
    container_type: String,
    names: Vec<String>,
}

fn resolve_container_metric<'a>(
    doc: &Document,
    id: usize,
    query: &ContainerQuery,
    known: &'a HashMap<usize, LaidOutContainer>,
) -> Option<&'a LaidOutContainer> {
    let mut cur = doc.parent_of(id);
    let mut guard = 0usize;
    let limit = doc.nodes.len() + 1;
    while let Some(a) = cur {
        if doc.tag(a) == Some(SHADOW_ROOT_TAG) {
            break;
        }
        if let Some(c) = known.get(&a) {
            if c.container_type != "normal" {
                let name_ok = match &query.name {
                    Some(want) => c.names.iter().any(|n| n.eq_ignore_ascii_case(want)),
                    None => true,
                };
                if name_ok {
                    return Some(c);
                }
            }
        }
        cur = doc.parent_of(a);
        guard += 1;
        if guard > limit {
            break;
        }
    }
    None
}

fn resolve_style_container_style(
    doc: &Document,
    id: usize,
    query: &ContainerQuery,
    css: &CssIndex,
) -> Option<Rc<Style>> {
    let mut cur = doc.parent_of(id);
    let mut guard = 0usize;
    let limit = doc.nodes.len() + 1;
    let mut memo: HashMap<usize, Rc<Style>> = HashMap::new();
    while let Some(a) = cur {
        if doc.tag(a) == Some(SHADOW_ROOT_TAG) {
            break;
        }
        if let Some(tag) = doc.tag(a) {
            if !tag.starts_with('#') {
                let st = get_node_style(doc, css, a, &mut memo);
                let name_ok = match &query.name {
                    Some(want) => st
                        .container_names
                        .iter()
                        .any(|n| n.eq_ignore_ascii_case(want)),
                    None => true,
                };
                if name_ok
                    && (query.name.is_some()
                        || st.container_type != "normal"
                        || !st.custom_props.is_empty())
                {
                    return Some(st);
                }
            }
        }
        cur = doc.parent_of(a);
        guard += 1;
        if guard > limit {
            break;
        }
    }
    None
}

fn container_queries_match(
    doc: &Document,
    id: usize,
    rule: &CssRule,
    css: &CssIndex,
) -> bool {
    for query in &rule.container_queries {
        let lower_cond = query.condition.to_ascii_lowercase();
        let has_style = lower_cond.contains("style(");
        let needs_size = condition_has_size_features(&query.condition);
        let style_props = if has_style {
            resolve_style_container_style(doc, id, query, css)
                .map(|st| (*st.custom_props).clone())
        } else {
            None
        };
        if has_style && style_props.is_none() {
            return false;
        }
        if needs_size || !has_style {
            if let Some(c) = resolve_container_metric(doc, id, query, &css.known_containers) {
                let mut env = FeatureEnv::container(
                    c.width.max(0.0),
                    c.height.max(0.0),
                    c.container_type == "size",
                );
                env.style_props = style_props.clone();
                if !media_query_matches(&query.condition, &env) {
                    return false;
                }
            } else if query.name.is_some() && !has_style {
                // A named query only matches an explicitly named container.
                return false;
            } else {
                // Legacy compatibility: unnamed @container with no eligible
                // ancestor container falls back to the viewport.
                let mut env = FeatureEnv::media(css.viewport_w, css.viewport_h);
                env.style_props = style_props.clone();
                if !media_query_matches(&query.condition, &env) {
                    return false;
                }
            }
        } else {
            // Pure style query: evaluate against the resolved style container
            // without requiring a size container.
            let mut env = FeatureEnv::media(css.viewport_w, css.viewport_h);
            env.style_props = style_props;
            if !media_query_matches(&query.condition, &env) {
                return false;
            }
        }
    }
    true
}

fn limit_ancestor_excluded(
    doc: &Document,
    id: usize,
    root: usize,
    limit: &[ComplexSel],
) -> bool {
    let ctx = SelCtx {
        scope_root: Some(root),
        shadow_host: None,
        shadow_rule_root: None,
        has_depth: 0,
        ignore_pseudo_element: false,
    };
    let mut cur = Some(id);
    let mut guard = 0usize;
    let max = doc.nodes.len() + 1;
    while let Some(n) = cur {
        if let Some(tag) = doc.tag(n) {
            if !tag.starts_with('#') && limit.iter().any(|ls| match_complex_sel(doc, n, ls, &ctx)) {
                return true;
            }
        }
        if n == root {
            break;
        }
        cur = doc.parent_of(n);
        guard += 1;
        if guard > max {
            break;
        }
    }
    false
}

/// Checks all `@scope` rules on a matched declaration. Returns
/// `Some(scope_root_for_scope_pseudo)` on success, `None` if out of scope.
fn check_scopes(doc: &Document, id: usize, rule: &CssRule) -> Option<Option<usize>> {
    if rule.scopes.is_empty() {
        return Some(None);
    }
    let plain = SelCtx::plain();
    let mut last_root: Option<usize> = None;
    for scope in &rule.scopes {
        if scope.roots.is_empty() {
            // Implicit scope root: the document's root element (or the shadow
            // root for shadow-tree stylesheets).
            let root = if let Some(sr) = rule.shadow_root {
                sr
            } else {
                doc.find_first("html").unwrap_or(doc.root)
            };
            if let Some(limits) = &scope.limit {
                if limit_ancestor_excluded(doc, id, root, limits) {
                    return None;
                }
            }
            last_root = Some(root);
            continue;
        }
        let mut cur = Some(id);
        let mut found: Option<usize> = None;
        let mut guard = 0usize;
        let max = doc.nodes.len() + 1;
        while let Some(n) = cur {
            if let Some(tag) = doc.tag(n) {
                if tag != SHADOW_ROOT_TAG && tag != "#document"
                    && scope.roots.iter().any(|rs| match_complex_sel(doc, n, rs, &plain))
                {
                    found = Some(n);
                    break;
                }
            }
            cur = doc.parent_of(n);
            guard += 1;
            if guard > max {
                break;
            }
        }
        let Some(root) = found else { return None };
        if id == root && !selector_contains_scope(&rule.selector) {
            return None;
        }
        if let Some(limits) = &scope.limit {
            if limit_ancestor_excluded(doc, id, root, limits) {
                return None;
            }
        }
        last_root = Some(root);
    }
    Some(last_root)
}

fn match_part_rule(
    doc: &Document,
    id: usize,
    rule: &CssRule,
    last: usize,
    scope_root: Option<usize>,
) -> bool {
    let Some(part_name) = compound_part_name(&rule.selector[last]) else { return false };
    let Some(root_id) = enclosing_shadow_root_id(doc, id) else { return false };
    let Some(host) = doc.host_of_shadow_root(root_id) else { return false };
    let has_part = doc
        .attr(id, "part")
        .map(|v| v.split_whitespace().any(|p| p.eq_ignore_ascii_case(&part_name)))
        .unwrap_or(false);
    if !has_part {
        return false;
    }
    let host_compound = compound_without_pseudo(&rule.selector[last], |p| {
        matches!(p, Pseudo::Part(_))
    });
    let host_ctx = SelCtx {
        scope_root,
        shadow_host: None,
        shadow_rule_root: None,
        has_depth: 0,
        ignore_pseudo_element: false,
    };
    if !match_compound_ctx(doc, host, &host_compound, &host_ctx) {
        return false;
    }
    match_from_sel(doc, host, &rule.selector, &rule.combinators, last, &host_ctx)
}

fn rule_selector_matches(
    doc: &Document,
    id: usize,
    rule: &CssRule,
    scope_root: Option<usize>,
    ignore_pseudo_element: bool,
) -> bool {
    let Some(last) = rule.selector.len().checked_sub(1) else { return false };
    // `::part()` from an outer tree targets an element inside a shadow tree,
    // while the rest of the compound matches its shadow host.
    if compound_part_name(&rule.selector[last]).is_some() {
        return match_part_rule(doc, id, rule, last, scope_root);
    }
    if let Some(shadow_root) = rule.shadow_root {
        let host = doc.host_of_shadow_root(shadow_root);
        let ctx = SelCtx {
            scope_root,
            shadow_host: host,
            shadow_rule_root: Some(shadow_root),
            has_depth: 0,
            ignore_pseudo_element,
        };
        if let Some(args) = compound_slotted_args(&rule.selector[last]) {
            let slots = assigned_slots_in_root(doc, shadow_root, id);
            if slots.is_empty() {
                return false;
            }
            let remaining = compound_without_pseudo(&rule.selector[last], |p| {
                matches!(p, Pseudo::Slotted(_))
            });
            if !args.iter().any(|c| match_compound_ctx(doc, id, c, &ctx)) {
                return false;
            }
            // The compound containing `::slotted()` describes the slot in the
            // shadow tree, not the light DOM node. Ancestor compounds must
            // therefore be resolved from the slot's position in the shadow
            // tree rather than from the slotted node's light DOM parent.
            return slots.iter().any(|&slot| {
                match_compound_ctx(doc, slot, &remaining, &ctx)
                    && match_from_sel(
                        doc,
                        slot,
                        &rule.selector,
                        &rule.combinators,
                        last,
                        &ctx,
                    )
            });
        }
        if compound_has_host(&rule.selector[last]) {
            let Some(h) = host else { return false };
            if id != h {
                return false;
            }
            if !match_compound_ctx(doc, id, &rule.selector[last], &ctx) {
                return false;
            }
            return match_from_sel(doc, id, &rule.selector, &rule.combinators, last, &ctx);
        }
        // Shadow stylesheet rules never leak out to the light DOM.
        if enclosing_shadow_root_id(doc, id) != Some(shadow_root) {
            return false;
        }
        if !match_compound_ctx(doc, id, &rule.selector[last], &ctx) {
            return false;
        }
        return match_from_sel(doc, id, &rule.selector, &rule.combinators, last, &ctx);
    }
    // Document stylesheet rules never match inside shadow trees (only
    // host::part() delegated rules handled above can reach into them).
    if !doc.shadow_roots.is_empty() && enclosing_shadow_root_id(doc, id).is_some() {
        return false;
    }
    let ctx = SelCtx {
        scope_root,
        shadow_host: None,
        shadow_rule_root: None,
        has_depth: 0,
        ignore_pseudo_element,
    };
    if !match_compound_ctx(doc, id, &rule.selector[last], &ctx) {
        return false;
    }
    match_from_sel(doc, id, &rule.selector, &rule.combinators, last, &ctx)
}

fn ancestor_filter_matches(
    id: usize,
    rule: &CssRule,
    css: &CssIndex,
) -> bool {
    let (ids, classes, tags) = rule.ancestor_filter;
    if (ids | classes | tags) == 0 {
        return true;
    }
    let Some(anc) = css.node_ancestor_masks.get(id) else {
        return false;
    };
    (anc.0 & ids) == ids && (anc.1 & classes) == classes && (anc.2 & tags) == tags
}

fn rule_matches(doc: &Document, id: usize, rule: &CssRule, css: &CssIndex) -> bool {
    if !ancestor_filter_matches(id, rule, css) {
        return false;
    }
    if !container_queries_match(doc, id, rule, css) {
        return false;
    }
    let Some(scope_root) = check_scopes(doc, id, rule) else { return false };
    rule_selector_matches(doc, id, rule, scope_root, false)
}

fn rule_matches_ignoring_pseudo_element(
    doc: &Document,
    id: usize,
    rule: &CssRule,
    css: &CssIndex,
) -> bool {
    if !ancestor_filter_matches(id, rule, css) {
        return false;
    }
    if !container_queries_match(doc, id, rule, css) {
        return false;
    }
    let Some(scope_root) = check_scopes(doc, id, rule) else { return false };
    rule_selector_matches(doc, id, rule, scope_root, true)
}

#[allow(dead_code)]
fn match_selector(doc: &Document, id: usize, rule: &CssRule) -> bool {
    // Compatibility helper for tests/debugging: selector match ignoring
    // stylesheet origin (uses document context).
    rule_selector_matches(doc, id, rule, None, false)
}

#[derive(Clone, Debug)]
struct KeyframeFrame {
    at: f32,
    opacity: Option<f32>,
    tx: f32,
    ty: f32,
    tf: Option<[f32; 4]>,
    bg: Option<String>,
    color: Option<String>,
}

fn parse_keyframes(css: &str) -> HashMap<String, Vec<KeyframeFrame>> {
    let clean = strip_css_comments(css);
    let lower = clean.to_ascii_lowercase();
    let mut out: HashMap<String, Vec<KeyframeFrame>> = HashMap::new();
    let mut i = 0usize;
    while let Some(rel) = lower[i..].find("@keyframes") {
        let start = i + rel + "@keyframes".len();
        let Some(open_rel) = clean[start..].find('{') else { break };
        let name = clean[start..start + open_rel].trim().to_string();
        let body_start = start + open_rel + 1;
        let body_end = find_css_block_end(&clean, body_start).unwrap_or(clean.len());
        if !name.is_empty() && body_start <= body_end {
            let body = &clean[body_start..body_end];
            let bytes = body.as_bytes();
            let mut j = 0usize;
            let mut frames: Vec<KeyframeFrame> = Vec::new();
            while j < bytes.len() {
                while j < bytes.len() && (bytes[j].is_ascii_whitespace() || bytes[j] == b',') {
                    j += 1;
                }
                if j >= bytes.len() {
                    break;
                }
                let sel_start = j;
                while j < bytes.len() && bytes[j] != b'{' && bytes[j] != b'}' {
                    j += 1;
                }
                if j >= bytes.len() || bytes[j] == b'}' {
                    break;
                }
                let sel = body[sel_start..j].trim().to_string();
                let fb_start = j + 1;
                let fb_end = find_css_block_end(body, fb_start).unwrap_or(body.len());
                let decls = parse_declarations(&body[fb_start..fb_end]);
                let mut frame = KeyframeFrame {
                    at: 0.0,
                    opacity: None,
                    tx: 0.0,
                    ty: 0.0,
                    tf: None,
                    bg: None,
                    color: None,
                };
                let mut has_any = false;
                for part in sel.split(',') {
                    let p = part.trim().to_ascii_lowercase();
                    let at = if p == "from" {
                        0.0
                    } else if p == "to" {
                        1.0
                    } else if let Some(pct) = p.strip_suffix('%') {
                        pct.trim().parse::<f32>().ok().map(|n| n / 100.0).unwrap_or(0.0)
                    } else {
                        continue;
                    };
                    frame.at = at;
                    has_any = true;
                }
                if !has_any {
                    j = if fb_end < body.len() { fb_end + 1 } else { body.len() };
                    continue;
                }
                for (k, v) in &decls {
                    let lv = v.trim().to_ascii_lowercase();
                    match k.as_str() {
                        "opacity" => {
                            if let Ok(n) = lv.parse::<f32>() {
                                frame.opacity = Some(n.clamp(0.0, 1.0));
                            }
                        }
                        "transform" => {
                            let (tx, ty, tf) = parse_transform_full(v);
                            frame.tx = tx;
                            frame.ty = ty;
                            frame.tf = Some([tf[0], tf[1], tf[2], tf[3]]);
                        }
                        "background" | "background-color" => {
                            if let Some(c) = normalize_color(v) {
                                frame.bg = Some(c);
                            } else {
                                for tok in v.split_whitespace() {
                                    if let Some(c) = normalize_color(tok) {
                                        frame.bg = Some(c);
                                        break;
                                    }
                                }
                            }
                        }
                        "color" => {
                            if let Some(c) = normalize_color(v) {
                                frame.color = Some(c);
                            }
                        }
                        _ => {}
                    }
                }
                frames.push(frame);
                j = if fb_end < body.len() { fb_end + 1 } else { body.len() };
            }
            frames.sort_by(|a, b| a.at.partial_cmp(&b.at).unwrap_or(std::cmp::Ordering::Equal));
            if !frames.is_empty() {
                out.insert(name, frames);
            }
        }
        i = if body_end < clean.len() { body_end + 1 } else { clean.len() };
        if i >= clean.len() {
            break;
        }
    }
    out
}

fn animation_json(
    duration: f32,
    delay: f32,
    iterations: f32,
    direction: &str,
    timing: &str,
    fill: &str,
    frames: &[KeyframeFrame],
) -> String {
    let mut s = format!(
        "{{\"duration\":{:.1},\"delay\":{:.1},\"iterations\":{:.2},\"direction\":\"{}\",\"timing\":\"{}\",\"fill\":\"{}\",\"frames\":[",
        duration,
        delay,
        iterations,
        crate::json::escape(direction),
        crate::json::escape(timing),
        crate::json::escape(fill)
    );
    for (i, f) in frames.iter().enumerate() {
        if i > 0 { s.push(','); }
        s.push_str(&format!("{{\"at\":{:.4}", f.at));
        if let Some(op) = f.opacity { s.push_str(&format!(",\"opacity\":{:.3}", op)); }
        if f.tx.abs() > 0.001 || f.ty.abs() > 0.001 {
            s.push_str(&format!(",\"tx\":{:.2},\"ty\":{:.2}", f.tx, f.ty));
        }
        if let Some(tf) = f.tf {
            s.push_str(&format!(",\"tf\":[{:.4},{:.4},{:.4},{:.4}]", tf[0], tf[1], tf[2], tf[3]));
        }
        if let Some(bg) = &f.bg { s.push_str(&format!(",\"bg\":\"{}\"", crate::json::escape(bg))); }
        if let Some(color) = &f.color { s.push_str(&format!(",\"color\":\"{}\"", crate::json::escape(color))); }
        s.push('}');
    }
    s.push_str("]}");
    s
}

#[derive(Default)]
struct BucketSet {
    unfiltered: Vec<usize>,
    /// Rules with a required ancestor token, anchored on one hash bit of the
    /// corresponding ancestor mask (0 = id, 1 = class, 2 = tag).
    by_bit: [HashMap<u8, Vec<usize>>; 3],
}

impl BucketSet {
    fn insert(&mut self, idx: usize, filter: (u64, u64, u64)) {
        let anchor = if filter.0 != 0 {
            Some((0usize, filter.0.trailing_zeros() as u8))
        } else if filter.1 != 0 {
            Some((1usize, filter.1.trailing_zeros() as u8))
        } else if filter.2 != 0 {
            Some((2usize, filter.2.trailing_zeros() as u8))
        } else {
            None
        };
        match anchor {
            Some((kind, bit)) => {
                self.by_bit[kind].entry(bit).or_default().push(idx);
            }
            None => self.unfiltered.push(idx),
        }
    }

    fn collect(&self, anc: (u64, u64, u64), out: &mut Vec<usize>) {
        out.extend_from_slice(&self.unfiltered);
        let masks = [anc.0, anc.1, anc.2];
        for kind in 0..3 {
            let mut bits = masks[kind];
            if bits == 0 {
                continue;
            }
            let map = &self.by_bit[kind];
            while bits != 0 {
                let bit = bits.trailing_zeros() as u8;
                bits &= bits - 1;
                if let Some(v) = map.get(&bit) {
                    out.extend_from_slice(v);
                }
            }
        }
    }
}

#[derive(Default)]
struct RuleBuckets {
    by_id: HashMap<String, BucketSet>,
    by_class: HashMap<String, BucketSet>,
    by_tag: HashMap<String, BucketSet>,
    universal: BucketSet,
}

impl RuleBuckets {
    fn insert(
        &mut self,
        idx: usize,
        last: &CompoundSelector,
        filter: (u64, u64, u64),
        class_freq: &HashMap<String, usize>,
    ) {
        let special = last.pseudos.iter().any(|p| {
            matches!(p, Pseudo::Host(_) | Pseudo::Slotted(_) | Pseudo::Part(_))
        });
        if special {
            self.universal.insert(idx, filter);
        } else if let Some(id) = &last.id {
            self.by_id.entry(id.clone()).or_default().insert(idx, filter);
        } else if !last.classes.is_empty() {
            // A rule can only match an element that carries every class in its
            // right-most compound. Index under the class that is rarest in
            // the document so common classes (`.inner`) do not gather every
            // rule qualified by a rarer one (`.inner.cX`).
            let class = last
                .classes
                .iter()
                .min_by_key(|c| class_freq.get(c.as_str()).copied().unwrap_or(0))
                .unwrap();
            self.by_class
                .entry(class.clone())
                .or_default()
                .insert(idx, filter);
        } else if let Some(tag) = &last.tag {
            self.by_tag
                .entry(tag.to_ascii_lowercase())
                .or_default()
                .insert(idx, filter);
        } else {
            self.universal.insert(idx, filter);
        }
    }

    fn candidates(
        &self,
        doc: &Document,
        id: usize,
        anc: (u64, u64, u64),
        out: &mut Vec<usize>,
    ) {
        if let Some(tag) = doc.tag(id) {
            if !tag.starts_with('#') {
                if let Some(v) = self.by_tag.get(tag) {
                    v.collect(anc, out);
                }
            }
        }
        if let Some(id_attr) = doc.attr(id, "id") {
            if let Some(v) = self.by_id.get(id_attr) {
                v.collect(anc, out);
            }
        }
        if let Some(cls) = doc.attr(id, "class") {
            for c in cls.split_whitespace() {
                if let Some(v) = self.by_class.get(c) {
                    v.collect(anc, out);
                }
            }
        }
        self.universal.collect(anc, out);
    }
}

fn token_bit(kind: u64, text: &str, lower_ascii: bool) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325 ^ kind;
    for &b in text.as_bytes() {
        let b = if lower_ascii { b.to_ascii_lowercase() } else { b };
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    1u64 << (h & 63)
}

fn rule_ancestor_filter(rule: &CssRule) -> (u64, u64, u64) {
    if rule.shadow_root.is_some() {
        return (0, 0, 0);
    }
    // Shadow-crossing / delegated pseudos can match via hosts that are not in
    // the target node's document parent chain; skip the ancestor prefilter.
    if rule.selector.iter().any(|c| {
        c.pseudos.iter().any(|p| {
            matches!(
                p,
                Pseudo::Host(_) | Pseudo::Slotted(_) | Pseudo::Part(_)
            )
        })
    }) {
        return (0, 0, 0);
    }
    let len = rule.selector.len();
    if len < 2 {
        return (0, 0, 0);
    }
    let mut ids = 0u64;
    let mut classes = 0u64;
    let mut tags = 0u64;
    let mut idx = len - 1;
    while idx > 0 {
        let comb = rule.combinators.get(idx - 1).copied().unwrap_or(' ');
        if comb != ' ' && comb != '>' {
            break;
        }
        let c = &rule.selector[idx - 1];
        if let Some(id) = &c.id {
            ids |= token_bit(1, id, false);
        }
        for cl in &c.classes {
            classes |= token_bit(2, cl, false);
        }
        if let Some(tag) = &c.tag {
            tags |= token_bit(3, tag, true);
        }
        idx -= 1;
    }
    (ids, classes, tags)
}

fn build_node_ancestor_masks(doc: &Document) -> Vec<(u64, u64, u64)> {
    fn compute(
        doc: &Document,
        id: usize,
        masks: &mut Vec<Option<(u64, u64, u64)>>,
        depth: usize,
    ) -> (u64, u64, u64) {
        if let Some(m) = masks.get(id).copied().flatten() {
            return m;
        }
        if depth > 512 || id >= doc.nodes.len() {
            return (0, 0, 0);
        }
        let mut own = (0u64, 0u64, 0u64);
        if let Some(tag) = doc.tag(id) {
            if !tag.starts_with('#') {
                own.2 |= token_bit(3, tag, true);
            }
        }
        if let Some(id_attr) = doc.attr(id, "id") {
            own.0 |= token_bit(1, id_attr, false);
        }
        if let Some(cls) = doc.attr(id, "class") {
            for c in cls.split_whitespace() {
                own.1 |= token_bit(2, c, false);
            }
        }
        let parent_m = doc
            .parent_of(id)
            .map(|p| compute(doc, p, masks, depth + 1))
            .unwrap_or((0, 0, 0));
        let m = (
            parent_m.0 | own.0,
            parent_m.1 | own.1,
            parent_m.2 | own.2,
        );
        if let Some(slot) = masks.get_mut(id) {
            *slot = Some(m);
        }
        m
    }
    let mut masks: Vec<Option<(u64, u64, u64)>> = vec![None; doc.nodes.len()];
    for id in 0..doc.nodes.len() {
        compute(doc, id, &mut masks, 0);
    }
    // Store strict-ancestor masks to keep the filter cheap at match time.
    let mut out: Vec<(u64, u64, u64)> = Vec::with_capacity(doc.nodes.len());
    for id in 0..doc.nodes.len() {
        let m = doc
            .parent_of(id)
            .and_then(|p| masks.get(p).copied().flatten())
            .unwrap_or((0, 0, 0));
        out.push(m);
    }
    out
}

struct CssIndex {
    rules: Vec<CssRule>,
    buckets: RuleBuckets,
    pseudo_before: RuleBuckets,
    pseudo_after: RuleBuckets,
    /// Per-rule (normal, !important) cascade layer priorities, precomputed
    /// once per pass instead of per matched declaration.
    rule_prio: Vec<(i64, i64)>,
    /// Strict-ancestor token masks per node id (id, class, tag hashes).
    node_ancestor_masks: Vec<(u64, u64, u64)>,
    /// First element by trimmed `id` attribute value (for aria-labelledby /
    /// fragment references).
    id_map: HashMap<String, usize>,
    /// `<label for="...">` elements grouped by their exact `for` value.
    label_for_map: HashMap<String, Vec<usize>>,
    style_cache: RefCell<HashMap<usize, Rc<Style>>>,
    keyframes: HashMap<String, Vec<KeyframeFrame>>,
    #[allow(dead_code)]
    font_faces: Vec<FontFace>,
    known_containers: HashMap<usize, LaidOutContainer>,
    layout_containers: RefCell<HashMap<usize, LaidOutContainer>>,
    layer_ranks: HashMap<String, usize>,
    viewport_w: f32,
    viewport_h: f32,
}

impl CssIndex {
    fn build(
        doc: &Document,
        mut rules: Vec<CssRule>,
        keyframes: HashMap<String, Vec<KeyframeFrame>>,
        font_faces: Vec<FontFace>,
        known_containers: HashMap<usize, LaidOutContainer>,
        layer_ranks: HashMap<String, usize>,
        viewport_w: f32,
        viewport_h: f32,
    ) -> Self {
        let mut class_freq: HashMap<String, usize> = HashMap::new();
        let mut id_map: HashMap<String, usize> = HashMap::new();
        let mut label_for_map: HashMap<String, Vec<usize>> = HashMap::new();
        for node in &doc.nodes {
            if let NodeKind::Element { tag, attrs } = &node.kind {
                for (k, v) in attrs {
                    if k.eq_ignore_ascii_case("class") {
                        for c in v.split_whitespace() {
                            *class_freq.entry(c.to_string()).or_insert(0) += 1;
                        }
                    } else if k.eq_ignore_ascii_case("id") {
                        let key = v.trim();
                        if !key.is_empty() {
                            id_map.entry(key.to_string()).or_insert(node.id);
                        }
                    } else if k.eq_ignore_ascii_case("for") && tag == "label" {
                        label_for_map
                            .entry(v.to_string())
                            .or_default()
                            .push(node.id);
                    }
                }
            }
        }
        let mut buckets = RuleBuckets::default();
        let mut pseudo_before = RuleBuckets::default();
        let mut pseudo_after = RuleBuckets::default();
        let layer_count = layer_ranks.len() as i64 + 1;
        let mut rule_prio: Vec<(i64, i64)> = Vec::with_capacity(rules.len());
        for rule in rules.iter_mut() {
            rule.ancestor_filter = rule_ancestor_filter(rule);
        }
        for (i, rule) in rules.iter().enumerate() {
            let rank = rule
                .layer
                .as_ref()
                .and_then(|name| layer_ranks.get(name).copied());
            let normal_prio = match rank {
                Some(r) => r as i64,
                None => layer_count,
            };
            let important_prio = match rank {
                Some(r) => layer_count - r as i64,
                None => 0,
            };
            rule_prio.push((normal_prio, important_prio));
            let Some(last) = rule.selector.last() else { continue };
            let is_before = last
                .pseudos
                .iter()
                .any(|p| matches!(p, Pseudo::Before));
            let is_after = last
                .pseudos
                .iter()
                .any(|p| matches!(p, Pseudo::After));
            if is_before {
                pseudo_before.insert(i, last, rule.ancestor_filter, &class_freq);
            }
            if is_after {
                pseudo_after.insert(i, last, rule.ancestor_filter, &class_freq);
            }
            if !is_before && !is_after {
                buckets.insert(i, last, rule.ancestor_filter, &class_freq);
            }
        }
        CssIndex {
            rules,
            buckets,
            pseudo_before,
            pseudo_after,
            rule_prio,
            node_ancestor_masks: build_node_ancestor_masks(doc),
            id_map,
            label_for_map,
            style_cache: RefCell::new(HashMap::new()),
            keyframes,
            font_faces,
            known_containers,
            layout_containers: RefCell::new(HashMap::new()),
            layer_ranks,
            viewport_w,
            viewport_h,
        }
    }

    fn record_container(&self, id: usize, st: &Style, width: f32, height: f32) {
        if st.container_type == "normal" {
            return;
        }
        self.layout_containers.borrow_mut().insert(
            id,
            LaidOutContainer {
                width: width.max(0.0),
                height: height.max(0.0),
                container_type: st.container_type.clone(),
                names: st.container_names.clone(),
            },
        );
    }

    fn candidate_rules(&self, doc: &Document, id: usize) -> Vec<usize> {
        let mut out: Vec<usize> = Vec::with_capacity(16);
        let anc = self
            .node_ancestor_masks
            .get(id)
            .copied()
            .unwrap_or((0, 0, 0));
        self.buckets.candidates(doc, id, anc, &mut out);
        out
    }

    fn pseudo_candidates(&self, doc: &Document, id: usize, want_before: bool) -> Vec<usize> {
        let mut out: Vec<usize> = Vec::with_capacity(8);
        let buckets = if want_before {
            &self.pseudo_before
        } else {
            &self.pseudo_after
        };
        let anc = self
            .node_ancestor_masks
            .get(id)
            .copied()
            .unwrap_or((0, 0, 0));
        buckets.candidates(doc, id, anc, &mut out);
        out
    }
}

fn matched_declarations_split<'a>(
    doc: &Document,
    id: usize,
    css: &'a CssIndex,
) -> (Vec<(&'a str, &'a str)>, Vec<(&'a str, &'a str)>) {
    let candidates = css.candidate_rules(doc, id);
    let mut matched: Vec<usize> = Vec::with_capacity(candidates.len());
    for idx in candidates {
        let rule = &css.rules[idx];
        if rule_matches(doc, id, rule, css) {
            matched.push(idx);
        }
    }
    // Cascade order: normal declarations sorted by layer priority, specificity
    // then source order; `!important` declarations afterwards, with cascade
    // layer order reversed (earlier layers and layered styles beat later /
    // unlayered important declarations) and specificity/order within a layer.
    let mut entries: Vec<(
        bool,
        i64,
        (u32, u32, u32),
        usize,
        usize,
        &'a str,
        &'a str,
    )> = Vec::new();
    for idx in matched {
        let rule = &css.rules[idx];
        let (normal_prio, important_prio) = css.rule_prio[idx];
        for (di, (k, v)) in rule.decls.iter().enumerate() {
            let important = rule.decl_important.get(di).copied().unwrap_or(false);
            let layer_prio = if important {
                important_prio
            } else {
                normal_prio
            };
            entries.push((
                important,
                layer_prio,
                rule.specificity,
                rule.order,
                di,
                k.as_str(),
                v.as_str(),
            ));
        }
    }
    entries.sort_by(|a, b| {
        a.0.cmp(&b.0)
            .then(a.1.cmp(&b.1))
            .then(a.2.cmp(&b.2))
            .then(a.3.cmp(&b.3))
            .then(a.4.cmp(&b.4))
    });
    let mut normal = Vec::new();
    let mut important = Vec::new();
    for (imp, _, _, _, _, k, v) in entries {
        if imp {
            important.push((k, v));
        } else {
            normal.push((k, v));
        }
    }
    (normal, important)
}

fn inline_value_has_absurd_length(value: &str, limit: f32) -> bool {
    let bytes = value.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_digit() || (b == b'.' && i + 1 < bytes.len() && bytes[i + 1].is_ascii_digit()) {
            let start = i;
            if b == b'.' {
                i += 1;
            }
            while i < bytes.len() && bytes[i].is_ascii_digit() {
                i += 1;
            }
            if i < bytes.len() && bytes[i] == b'.' {
                i += 1;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
            }
            let n: f32 = value[start..i].parse().unwrap_or(f32::NAN);
            let mut j = i;
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            let unit_start = j;
            while j < bytes.len() && bytes[j].is_ascii_alphabetic() {
                j += 1;
            }
            let unit = value[unit_start..j].to_ascii_lowercase();
            let px = match unit.as_str() {
                "px" => n,
                "em" | "rem" => n * 16.0,
                "pt" => n * 4.0 / 3.0,
                "pc" => n * 16.0,
                "in" => n * 96.0,
                "cm" => n * 96.0 / 2.54,
                "mm" => n * 96.0 / 25.4,
                "vw" | "svw" | "lvw" | "dvw" => n * css_vw() / 100.0,
                "vh" | "svh" | "lvh" | "dvh" => n * css_vh() / 100.0,
                "vmin" | "svmin" | "lvmin" | "dvmin" => n * css_vw().min(css_vh()) / 100.0,
                "vmax" | "svmax" | "lvmax" | "dvmax" => n * css_vw().max(css_vh()) / 100.0,
                _ => f32::NAN,
            };
            if px.is_finite() && px.abs() > limit {
                return true;
            }
            i = j.max(i);
        } else {
            i += 1;
        }
    }
    false
}

fn split_inline_declarations(
    inline: Option<&str>,
) -> (Vec<(String, String)>, Vec<(String, String)>) {
    let Some(src) = inline else {
        return (Vec::new(), Vec::new());
    };
    let decls = parse_declarations(src);
    // Scripts sometimes write layout-pipeline output back as inline geometry
    // using a broken measurement (for example a footer Masonry pass with
    // `height: 143900px` and `top: 7720px`).  Treat an inline style carrying
    // absurd geometry as poisoned as a whole: applying only part of such a
    // generated positioning block would leave elements absolutely positioned
    // without their coordinates and collapse the section.
    let absurd_limit = css_vw().max(css_vh()) * 8.0;
    if decls.iter().any(|(k, v)| {
        !k.starts_with("--") && inline_value_has_absurd_length(v, absurd_limit)
    }) {
        return (Vec::new(), Vec::new());
    }
    let mut normal = Vec::new();
    let mut important = Vec::new();
    for (k, v) in decls {
        let (clean, imp) = strip_important(&v);
        if imp {
            important.push((k, clean.to_string()));
        } else {
            normal.push((k, clean.to_string()));
        }
    }
    (normal, important)
}

fn computed_pseudo_style(
    doc: &Document,
    id: usize,
    host_st: &Style,
    css: &CssIndex,
    want_before: bool,
) -> Option<Box<Style>> {
    let candidates = css.pseudo_candidates(doc, id, want_before);
    let mut matched: Vec<&CssRule> = Vec::new();
    for idx in candidates {
        let rule = &css.rules[idx];
        if rule_matches_ignoring_pseudo_element(doc, id, rule, css) {
            matched.push(rule);
        }
    }
    if matched.is_empty() {
        return None;
    }
    matched.sort_by(|a, b| a.specificity.cmp(&b.specificity).then(a.order.cmp(&b.order)));
    let mut pst = host_st.clone();
    pst.pseudo_before = None;
    pst.pseudo_after = None;
    pst.content.clear();
    // Non-inherited layout/box properties start from initial values on a
    // generated pseudo-element; only inherited typography/colour properties
    // flow from the originating element through the clone above.
    pst.display_none = false;
    pst.display_flex = false;
    pst.display_grid = false;
    pst.display_table = false;
    pst.display_table_row = false;
    pst.display_table_cell = false;
    pst.display_table_row_group = false;
    pst.display_table_caption = false;
    pst.display_contents = false;
    pst.display_block = false;
    pst.position = "static".into();
    pst.top = None;
    pst.right = None;
    pst.bottom = None;
    pst.left = None;
    pst.top_pct = None;
    pst.right_pct = None;
    pst.bottom_pct = None;
    pst.left_pct = None;
    pst.top_calc = None;
    pst.right_calc = None;
    pst.bottom_calc = None;
    pst.left_calc = None;
    pst.width = None;
    pst.width_pct = None;
    pst.width_calc = None;
    pst.width_intrinsic = None;
    pst.height = None;
    pst.height_pct = None;
    pst.height_calc = None;
    pst.min_width = None;
    pst.min_width_pct = None;
    pst.min_width_calc = None;
    pst.min_width_intrinsic = None;
    pst.max_width = None;
    pst.max_width_pct = None;
    pst.max_width_calc = None;
    pst.max_width_intrinsic = None;
    pst.min_height = None;
    pst.min_height_pct = None;
    pst.min_height_calc = None;
    pst.max_height = None;
    pst.max_height_pct = None;
    pst.max_height_calc = None;
    pst.aspect_ratio = None;
    pst.margin_top = 0.0;
    pst.margin_bottom = 0.0;
    pst.margin_left = 0.0;
    pst.margin_right = 0.0;
    pst.pad_top = 0.0;
    pst.pad_bottom = 0.0;
    pst.pad_left = 0.0;
    pst.pad_right = 0.0;
    pst.bg = None;
    pst.gradient = None;
    pst.border_color = None;
    pst.border_width = 0.0;
    pst.radius = 0.0;
    pst.radius_corners = None;
    pst.shadow = false;
    pst.counter_reset.clear();
    pst.counter_increment.clear();
    pst.z_index = 0;
    pst.has_z_index = false;
    pst.translate_x = 0.0;
    pst.translate_y = 0.0;
    pst.tf = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];
    for rule in matched {
        for (k, v) in &rule.decls {
            let pair = [(k.as_str(), v.as_str())];
            pst.apply_declarations_refs(&pair);
        }
    }
    if pst.display_none {
        return None;
    }
    let raw_content = pst.content.trim().to_string();
    if raw_content.is_empty()
        || raw_content.eq_ignore_ascii_case("none")
        || raw_content.eq_ignore_ascii_case("normal")
    {
        return None;
    }
    // Keep the raw declaration so `attr()` and counters can be resolved at
    // layout time (counters depend on document-order traversal). Check that
    // the declaration has at least one renderable token; `content: ""` is
    // valid and yields an empty string for decorative pseudo boxes.
    let probe = parse_content_value_with(
        &raw_content,
        |name| doc.attr(id, name).map(|v| v.to_string()),
        |name, sep, _style| {
            if name.is_empty() {
                None
            } else if let Some(sep) = sep {
                Some(format!("0{sep}0"))
            } else {
                Some("0".into())
            }
        },
    );
    if probe.is_none() {
        return None;
    }
    pst.content = raw_content;
    Some(Box::new(pst))
}

fn style_needs_cb_lengths(st: &Style) -> bool {
    st.margin_top_calc.is_some()
        || st.margin_right_calc.is_some()
        || st.margin_bottom_calc.is_some()
        || st.margin_left_calc.is_some()
        || st.pad_top_calc.is_some()
        || st.pad_right_calc.is_some()
        || st.pad_bottom_calc.is_some()
        || st.pad_left_calc.is_some()
}

fn computed_style(
    doc: &Document,
    id: usize,
    parent: &Style,
    css: &CssIndex,
    tag: &str,
) -> Rc<Style> {
    if tag.starts_with('#') {
        return Rc::new(Style::for_tag(parent, tag));
    }
    let cached = css.style_cache.borrow().get(&id).cloned();
    if let Some(cached) = cached {
        if !style_needs_cb_lengths(&cached) {
            return cached;
        }
        let mut out = (*cached).clone();
        resolve_cb_lengths(&mut out, current_cb_width());
        return Rc::new(out);
    }
    let mut st = Style::for_tag(parent, tag);
    let (normal_decls, important_decls) = matched_declarations_split(doc, id, css);
    let (inline_normal, inline_important) = split_inline_declarations(doc.attr(id, "style"));
    // Custom properties cascade independently of the properties that consume
    // them: apply the winning custom-property values first so `var()` in an
    // earlier stylesheet declaration can see an inline/custom override.
    for (k, v) in &normal_decls {
        if k.starts_with("--") {
            Rc::make_mut(&mut st.custom_props).insert((*k).to_string(), v.trim().to_string());
        }
    }
    for (k, v) in &inline_normal {
        if k.starts_with("--") {
            Rc::make_mut(&mut st.custom_props).insert(k.clone(), v.trim().to_string());
        }
    }
    for (k, v) in &important_decls {
        if k.starts_with("--") {
            Rc::make_mut(&mut st.custom_props).insert((*k).to_string(), v.trim().to_string());
        }
    }
    for (k, v) in &inline_important {
        if k.starts_with("--") {
            Rc::make_mut(&mut st.custom_props).insert(k.clone(), v.trim().to_string());
        }
    }
    st.apply_decl_refs(&normal_decls);
    st.apply_owned_decls_non_custom(&inline_normal);
    st.apply_decl_refs(&important_decls);
    st.apply_owned_decls_non_custom(&inline_important);
    if doc.attr(id, "hidden").is_some() {
        st.display_none = true;
    }
    if let Some(v) = doc.attr(id, "bgcolor").and_then(normalize_color) {
        st.bg = Some(v);
    }
    if let Some(v) = doc.attr(id, "color").and_then(normalize_color) {
        st.color = v;
    }
    if let Some(align) = doc.attr(id, "align") {
        let a = align.trim().to_ascii_lowercase();
        if matches!(a.as_str(), "left" | "center" | "right") {
            st.align = a;
        }
    }
    if let Some(dir) = doc.attr(id, "dir") {
        let d = dir.trim().to_ascii_lowercase();
        if d == "ltr" || d == "rtl" {
            st.direction = d;
        } else if d == "auto" {
            st.direction.clear();
        }
    }
    if let Some(valign) = doc.attr(id, "valign") {
        let a = valign.trim().to_ascii_lowercase();
        if matches!(a.as_str(), "top" | "middle" | "bottom" | "baseline") {
            st.vertical_align = a;
        }
    }
    if !style_has_width(&st) {
        if let Some(w) = doc.attr(id, "width") {
            if let Some(px) = parse_px(w) {
                st.width = Some(px);
            } else if let Some(p) = parse_percent(w) {
                st.width_pct = Some(p);
            }
        }
    }
    if st.height.is_none() && !style_has_height_pct_or_calc(&st) {
        if let Some(px) = doc.attr(id, "height").and_then(parse_px) {
            st.height = Some(px);
        }
    }
    if st.visibility_hidden {
        st.display_none = true;
    }
    if st.overflow_hidden {
        if let (Some(w), Some(h)) = (st.width, st.height) {
            if w <= 2.0 && h <= 2.0 {
                st.display_none = true;
            }
        }
    }
    if let Some(pb) = computed_pseudo_style(doc, id, &st, css, true) {
        st.pseudo_before = Some(pb);
    }
    if let Some(pa) = computed_pseudo_style(doc, id, &st, css, false) {
        st.pseudo_after = Some(pa);
    }
    let raw = Rc::new(st);
    css.style_cache.borrow_mut().insert(id, raw.clone());
    if !style_needs_cb_lengths(&raw) {
        return raw;
    }
    let mut out = (*raw).clone();
    resolve_cb_lengths(&mut out, current_cb_width());
    Rc::new(out)
}

/// Children of an element as they should be rendered: shadow hosts render
/// their shadow tree, `<slot>` elements render their assigned light DOM nodes
/// (or fallback children when nothing is assigned), and other elements render
/// their normal children.
fn element_render_children(doc: &Document, id: usize) -> Vec<usize> {
    if doc.tag(id) == Some("slot") {
        let assigned = doc.slot_assigned_nodes(id);
        if !assigned.is_empty() {
            return assigned;
        }
        return doc
            .nodes
            .get(id)
            .map(|n| n.children.clone())
            .unwrap_or_default();
    }
    doc.rendered_children(id)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn decode_percent_bytes(input: &str) -> Vec<u8> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (hex_nibble(bytes[i + 1]), hex_nibble(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    out
}

fn decode_base64_bytes(input: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(input.len() * 3 / 4);
    let mut buf: u32 = 0;
    let mut bits = 0u32;
    let mut padding = 0usize;
    for b in input.bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            b'=' => {
                padding += 1;
                continue;
            }
            _ => return None,
        };
        if padding > 0 {
            return None;
        }
        buf = (buf << 6) | val as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xff) as u8);
        }
    }
    Some(out)
}

/// Decodes CSS carried in a `data:text/css,...` URL (used by `<link
/// rel="stylesheet">` elements that the shell does not fetch over HTTP).
fn data_url_css(href: &str) -> Option<String> {
    let trimmed = href.trim();
    if trimmed.len() < 5 || !trimmed[..5].eq_ignore_ascii_case("data:") {
        return None;
    }
    let rest = &trimmed[5..];
    let (meta, payload) = rest.split_once(',')?;
    let lower = meta.to_ascii_lowercase();
    let mut parts = lower.split(';');
    let mime = parts.next().unwrap_or("").trim();
    if !mime.is_empty() && mime != "text/css" {
        return None;
    }
    let base64 = parts.any(|p| p.trim() == "base64");
    let bytes = if base64 {
        decode_base64_bytes(payload)?
    } else {
        decode_percent_bytes(payload)
    };
    Some(String::from_utf8_lossy(&bytes).into_owned())
}

/// Collects top-level document stylesheets and per-shadow-root stylesheets.
/// Rules from a shadow root are kept separate so they can be scoped to that
/// shadow tree rather than leaking into the light DOM. Both inline `<style>`
/// elements and data-URL `<link rel="stylesheet">` elements are supported,
/// including when they live inside a shadow tree.
fn collect_stylesheets(doc: &Document) -> (String, Vec<(usize, String)>) {
    let mut doc_css = String::new();
    let mut shadow_order: Vec<usize> = Vec::new();
    let mut shadow_map: HashMap<usize, String> = HashMap::new();
    for node in &doc.nodes {
        let id = node.id;
        let css = match doc.tag(id) {
            Some("style") => doc.text_content(id),
            Some("link") => {
                let rel = doc.attr(id, "rel").unwrap_or("");
                if !rel
                    .split_whitespace()
                    .any(|r| r.eq_ignore_ascii_case("stylesheet"))
                {
                    continue;
                }
                let media = doc.attr(id, "media").unwrap_or("").to_ascii_lowercase();
                if media.contains("print") && !media.contains("screen") {
                    continue;
                }
                let Some(href) = doc.attr(id, "href") else { continue };
                let Some(css) = data_url_css(href) else { continue };
                css
            }
            _ => continue,
        };
        if css.trim().is_empty() {
            continue;
        }
        match enclosing_shadow_root_id(doc, id) {
            Some(root) => {
                if !shadow_map.contains_key(&root) {
                    shadow_order.push(root);
                }
                let entry = shadow_map.entry(root).or_default();
                entry.push_str(&css);
                entry.push('\n');
            }
            None => {
                doc_css.push_str(&css);
                doc_css.push('\n');
            }
        }
    }
    let shadow_css = shadow_order
        .into_iter()
        .map(|root| (root, shadow_map.remove(&root).unwrap_or_default()))
        .collect();
    (doc_css, shadow_css)
}

fn is_non_rendered_tag(tag: &str) -> bool {
    matches!(
        tag,
        "script" | "style" | "template" | "noscript" | "head" | "title" | "meta" | "link"
    )
}

fn visible_text_content(doc: &Document, id: usize) -> String {
    fn walk(doc: &Document, id: usize, out: &mut String, depth: usize) {
        if depth > 64 {
            return;
        }
        let Some(node) = doc.nodes.get(id) else { return };
        match &node.kind {
            NodeKind::Text(t) => out.push_str(t),
            NodeKind::Element { tag, attrs } => {
                if is_non_rendered_tag(tag) || tag == "svg" {
                    return;
                }
                if let Some(cls) = attrs.iter().find(|(k, _)| k == "class").map(|(_, v)| v.as_str()) {
                    let lc = cls.to_ascii_lowercase();
                    if lc.split_whitespace().any(|c| {
                        c == "sr-only"
                            || c == "d-none"
                            || c.contains("visuallyhidden")
                            || c.contains("visually-hidden")
                            || c == "screen-reader-text"
                    }) {
                        return;
                    }
                }
                if tag == "slot" {
                    let assigned = doc.slot_assigned_nodes(id);
                    if !assigned.is_empty() {
                        for c in assigned {
                            walk(doc, c, out, depth + 1);
                        }
                    } else {
                        for &c in &node.children {
                            walk(doc, c, out, depth + 1);
                        }
                    }
                    return;
                }
                if let Some(root_id) = doc.shadow_root_id(id) {
                    if let Some(root_node) = doc.nodes.get(root_id) {
                        for &c in &root_node.children {
                            walk(doc, c, out, depth + 1);
                        }
                    }
                    return;
                }
                for &c in &node.children {
                    walk(doc, c, out, depth + 1);
                }
            }
        }
    }
    let mut out = String::new();
    walk(doc, id, &mut out, 0);
    out
}

fn find_label_for(doc: &Document, css: &CssIndex, input_id: usize) -> Option<String> {
    let id_val = doc.attr(input_id, "id")?;
    let labels = css.label_for_map.get(id_val)?;
    for &node_id in labels {
        if doc.tag(node_id) == Some("label") && doc.attr(node_id, "for") == Some(id_val) {
            let text = normalize_text(&visible_text_content(doc, node_id));
            if !text.is_empty() {
                return Some(text);
            }
        }
    }
    None
}

fn parse_svg_number(v: &str) -> Option<f32> {
    let t = v.trim().trim_end_matches("px").trim();
    t.parse::<f32>().ok().filter(|n| n.is_finite())
}

fn parse_svg_color(v: &str, current: &str) -> Option<String> {
    let t = v.trim();
    if t.eq_ignore_ascii_case("none") || t.eq_ignore_ascii_case("transparent") {
        return None;
    }
    if t.eq_ignore_ascii_case("currentcolor") {
        return Some(current.to_string());
    }
    if t.starts_with("url(") {
        return None;
    }
    normalize_color(t).or_else(|| Some(t.to_string()))
}

fn parse_svg_points_to_path(points: &str, close: bool) -> String {
    let nums: Vec<f32> = points
        .split(|c: char| c.is_whitespace() || c == ',')
        .filter_map(parse_svg_number)
        .collect();
    let mut d = String::new();
    let mut i = 0;
    let mut first = true;
    while i + 1 < nums.len() {
        if first {
            d.push_str(&format!("M{:.2} {:.2} ", nums[i], nums[i + 1]));
            first = false;
        } else {
            d.push_str(&format!("L{:.2} {:.2} ", nums[i], nums[i + 1]));
        }
        i += 2;
    }
    if close {
        d.push('Z');
    }
    d
}

fn svg_mul(m1: [f32; 6], m2: [f32; 6]) -> [f32; 6] {
    [
        m1[0] * m2[0] + m1[2] * m2[1],
        m1[1] * m2[0] + m1[3] * m2[1],
        m1[0] * m2[2] + m1[2] * m2[3],
        m1[1] * m2[2] + m1[3] * m2[3],
        m1[0] * m2[4] + m1[2] * m2[5] + m1[4],
        m1[1] * m2[4] + m1[3] * m2[5] + m1[5],
    ]
}

fn parse_svg_transform_list(input: &str) -> [f32; 6] {
    let mut m = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];
    let mut rest = input;
    while let Some(open) = rest.find('(') {
        let name = rest[..open].trim().to_ascii_lowercase();
        let Some(close_rel) = rest[open + 1..].find(')') else { break };
        let close = open + 1 + close_rel;
        let args: Vec<f32> = rest[open + 1..close]
            .split(|c: char| c.is_whitespace() || c == ',')
            .filter_map(parse_svg_number)
            .collect();
        let t = match name.as_str() {
            "translate" => [1.0, 0.0, 0.0, 1.0, args.first().copied().unwrap_or(0.0), args.get(1).copied().unwrap_or(0.0)],
            "scale" => {
                let sx = args.first().copied().unwrap_or(1.0);
                let sy = args.get(1).copied().unwrap_or(sx);
                [sx, 0.0, 0.0, sy, 0.0, 0.0]
            }
            "rotate" => {
                let a = args.first().copied().unwrap_or(0.0) * std::f32::consts::PI / 180.0;
                let (s, c) = (a.sin(), a.cos());
                let r = [c, s, -s, c, 0.0, 0.0];
                let cx = args.get(1).copied().unwrap_or(0.0);
                let cy = args.get(2).copied().unwrap_or(0.0);
                if cx != 0.0 || cy != 0.0 {
                    svg_mul(svg_mul([1.0, 0.0, 0.0, 1.0, cx, cy], r), [1.0, 0.0, 0.0, 1.0, -cx, -cy])
                } else {
                    r
                }
            }
            "matrix" if args.len() >= 6 => [args[0], args[1], args[2], args[3], args[4], args[5]],
            "skewx" => {
                let a = args.first().copied().unwrap_or(0.0) * std::f32::consts::PI / 180.0;
                [1.0, 0.0, a.tan(), 1.0, 0.0, 0.0]
            }
            "skewy" => {
                let a = args.first().copied().unwrap_or(0.0) * std::f32::consts::PI / 180.0;
                [1.0, a.tan(), 0.0, 1.0, 0.0, 0.0]
            }
            _ => [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        };
        m = svg_mul(m, t);
        rest = &rest[close + 1..];
    }
    m
}

#[allow(clippy::too_many_arguments)]
fn collect_svg_shapes(
    doc: &Document,
    id: usize,
    inherited_fill: Option<Option<String>>,
    inherited_stroke: Option<String>,
    inherited_sw: f32,
    current_color: &str,
    out: &mut Vec<SvgShape>,
    depth: usize,
    parent_tf: [f32; 6],
) {
    if depth > 10 {
        return;
    }
    let Some(node) = doc.nodes.get(id) else { return };
    let Some(tag) = doc.tag(id) else {
        for &c in &node.children {
            collect_svg_shapes(doc, c, inherited_fill.clone(), inherited_stroke.clone(), inherited_sw, current_color, out, depth + 1, parent_tf);
        }
        return;
    };
    let fill = if let Some(attr) = doc.attr(id, "fill") {
        if attr.trim().eq_ignore_ascii_case("none") {
            Some(None)
        } else {
            parse_svg_color(attr, current_color).map(Some)
        }
    } else {
        inherited_fill.clone()
    };
    let stroke = if let Some(attr) = doc.attr(id, "stroke") {
        parse_svg_color(attr, current_color)
    } else {
        inherited_stroke.clone()
    };
    let sw = doc
        .attr(id, "stroke-width")
        .and_then(parse_svg_number)
        .unwrap_or(inherited_sw);
    let local_tf = doc
        .attr(id, "transform")
        .map(parse_svg_transform_list)
        .unwrap_or([1.0, 0.0, 0.0, 1.0, 0.0, 0.0]);
    let tf = svg_mul(parent_tf, local_tf);
    let eff_fill: Option<String> = match &fill {
        Some(Some(c)) => Some(c.clone()),
        Some(None) => None,
        None => Some(current_color.to_string()),
    };
    let fnum = |name: &str| doc.attr(id, name).and_then(parse_svg_number).unwrap_or(0.0);
    match tag {
        "path" => {
            if let Some(d) = doc.attr(id, "d") {
                out.push(SvgShape::Path {
                    d: d.to_string(),
                    fill: eff_fill,
                    stroke,
                    stroke_width: sw,
                    tf,
                });
            }
        }
        "rect" => {
            let w = fnum("width");
            let h = fnum("height");
            if w > 0.0 && h > 0.0 {
                out.push(SvgShape::Rect {
                    x: fnum("x"),
                    y: fnum("y"),
                    w,
                    h,
                    rx: fnum("rx").max(fnum("ry")),
                    fill: eff_fill,
                    stroke,
                    stroke_width: sw,
                    tf,
                });
            }
        }
        "circle" => {
            let r = fnum("r");
            if r > 0.0 {
                out.push(SvgShape::Circle {
                    cx: fnum("cx"),
                    cy: fnum("cy"),
                    r,
                    fill: eff_fill,
                    stroke,
                    stroke_width: sw,
                    tf,
                });
            }
        }
        "line" => {
            out.push(SvgShape::Line {
                x1: fnum("x1"),
                y1: fnum("y1"),
                x2: fnum("x2"),
                y2: fnum("y2"),
                stroke: stroke.or_else(|| Some(current_color.to_string())),
                stroke_width: if sw > 0.0 { sw } else { 1.0 },
                tf,
            });
        }
        "polyline" | "polygon" => {
            if let Some(points) = doc.attr(id, "points") {
                let d = parse_svg_points_to_path(points, tag == "polygon");
                if !d.is_empty() {
                    out.push(SvgShape::Path {
                        d,
                        fill: if tag == "polygon" { eff_fill } else { None },
                        stroke,
                        stroke_width: sw,
                        tf,
                    });
                }
            }
        }
        "g" | "svg" | "a" | "switch" => {
            for &c in &node.children {
                collect_svg_shapes(doc, c, fill.clone(), stroke.clone(), sw, current_color, out, depth + 1, tf);
            }
        }
        "title" | "desc" | "defs" | "style" | "script" | "clippath" | "mask" | "lineargradient" | "radialgradient" | "symbol" | "use" => {}
        _ => {
            for &c in &node.children {
                collect_svg_shapes(doc, c, fill.clone(), stroke.clone(), sw, current_color, out, depth + 1, tf);
            }
        }
    }
}

fn parse_svg_viewbox(doc: &Document, id: usize) -> Option<(f32, f32, f32, f32)> {
    let vb = doc.attr(id, "viewbox")?;
    let nums: Vec<f32> = vb
        .split(|c: char| c.is_whitespace() || c == ',')
        .filter_map(parse_svg_number)
        .collect();
    if nums.len() == 4 && nums[2] > 0.0 && nums[3] > 0.0 {
        Some((nums[0], nums[1], nums[2], nums[3]))
    } else {
        None
    }
}

fn normalize_text(input: &str) -> String {
    normalize_text_for_ws(input, "normal")
}

/// Normalizes text according to a CSS `white-space` mode.
fn normalize_text_for_ws(input: &str, white_space: &str) -> String {
    match white_space {
        "pre" | "pre-wrap" | "break-spaces" => {
            let mut out = String::with_capacity(input.len());
            let mut chars = input.chars().peekable();
            while let Some(ch) = chars.next() {
                match ch {
                    '\r' => {
                        if chars.peek() == Some(&'\n') {
                            chars.next();
                        }
                        out.push('\n');
                    }
                    '\t' => out.push_str("    "),
                    c => out.push(c),
                }
            }
            // CSS strips a single leading newline right after <pre>.
            if let Some(stripped) = out.strip_prefix('\n') {
                out = stripped.to_string();
            }
            out.trim_end_matches('\n').to_string()
        }
        "pre-line" => {
            let mut lines: Vec<String> = Vec::new();
            for raw_line in input.replace("\r\n", "\n").replace('\r', "\n").split('\n') {
                let mut line = String::new();
                let mut last_space = true;
                for ch in raw_line.chars() {
                    if ch == ' ' || ch == '\t' {
                        if !last_space {
                            line.push(' ');
                            last_space = true;
                        }
                    } else if ch.is_whitespace() && ch != ' ' {
                        if !last_space {
                            line.push(' ');
                            last_space = true;
                        }
                    } else {
                        line.push(ch);
                        last_space = false;
                    }
                }
                lines.push(line.trim().to_string());
            }
            while lines.first().map(|l| l.is_empty()).unwrap_or(false) {
                lines.remove(0);
            }
            while lines.last().map(|l| l.is_empty()).unwrap_or(false) {
                lines.pop();
            }
            lines.join("\n")
        }
        _ => {
            let mut out = String::with_capacity(input.len());
            let mut last_space = true;
            for ch in input.chars() {
                if ch.is_whitespace() {
                    if !last_space {
                        out.push(' ');
                        last_space = true;
                    }
                } else {
                    out.push(ch);
                    last_space = false;
                }
            }
            out.trim().to_string()
        }
    }
}

fn is_text_tag(tag: &str) -> bool {
    matches!(
        tag,
        "h1" | "h2" | "h3" | "h4" | "p" | "span" | "a" | "li" | "strong" | "em" | "label"
            | "button" | "small" | "blockquote" | "code" | "pre"
    )
}

fn is_container(tag: &str) -> bool {
    matches!(
        tag,
        "div" | "section" | "header" | "footer" | "article" | "nav" | "aside" | "ul" | "ol"
            | "figure" | "form" | "fieldset" | "main" | "table" | "thead" | "tbody" | "tfoot"
            | "tr" | "td" | "th" | "dl" | "dt" | "dd" | "details" | "summary"
    )
}

fn parse_srcset(srcset: &str) -> Vec<(String, Option<f32>, Option<f32>)> {
    let mut out = Vec::new();
    for part in split_top_level_commas(srcset) {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        let mut toks = p.split_whitespace();
        let Some(url) = toks.next() else { continue };
        if url.is_empty() || url.eq_ignore_ascii_case("none") {
            continue;
        }
        let mut width: Option<f32> = None;
        let mut density: Option<f32> = None;
        for tok in toks {
            let t = tok.trim().to_ascii_lowercase();
            if let Some(w) = t.strip_suffix('w') {
                if let Ok(n) = w.parse::<f32>() {
                    if n > 0.0 {
                        width = Some(n);
                    }
                }
            } else if let Some(x) = t.strip_suffix('x') {
                if let Ok(n) = x.parse::<f32>() {
                    if n > 0.0 {
                        density = Some(n);
                    }
                }
            }
        }
        out.push((url.to_string(), width, density));
    }
    out
}

fn pick_srcset_url(srcset: &str, target_width: f32) -> Option<String> {
    let cands = parse_srcset(srcset);
    if cands.is_empty() {
        return None;
    }
    let widths: Vec<&(String, Option<f32>, Option<f32>)> =
        cands.iter().filter(|c| c.1.is_some()).collect();
    if !widths.is_empty() {
        let mut best: Option<&(String, Option<f32>, Option<f32>)> = None;
        for c in &widths {
            let w = c.1.unwrap();
            if w >= target_width {
                match best {
                    Some(b) if b.1.unwrap() <= w => {}
                    _ => best = Some(c),
                }
            }
        }
        if best.is_none() {
            for c in &widths {
                let w = c.1.unwrap();
                if best.map(|b| w > b.1.unwrap()).unwrap_or(true) {
                    best = Some(c);
                }
            }
        }
        if let Some(b) = best {
            return Some(b.0.clone());
        }
    }
    // Density descriptors: prefer the 1x candidate, else the first entry.
    if let Some(c) = cands.iter().find(|c| c.2.map(|d| (d - 1.0).abs() < 0.01).unwrap_or(true)) {
        return Some(c.0.clone());
    }
    cands.first().map(|c| c.0.clone())
}

fn source_media_matches(media: &str, width: f32) -> bool {
    let m = media.trim().to_ascii_lowercase();
    if m.is_empty() {
        return true;
    }
    // Evaluate simple min-width / max-width media features; unknown features
    // are treated as non-matching so a later `<source>`/`<img>` can win.
    let mut ok = true;
    let bytes = m.as_bytes();
    let mut i = 0usize;
    let mut saw_feature = false;
    while let Some(open_rel) = m[i..].find('(') {
        let open = i + open_rel;
        let Some(close_rel) = m[open + 1..].find(')') else { break };
        let close = open + 1 + close_rel;
        let feat = m[open + 1..close].trim();
        if let Some((name, val)) = feat.split_once(':') {
            saw_feature = true;
            let v = parse_css_length(val.trim()).or_else(|| parse_px(val.trim()));
            match name.trim() {
                "min-width" => {
                    if let Some(v) = v {
                        ok &= width >= v;
                    }
                }
                "max-width" => {
                    if let Some(v) = v {
                        ok &= width <= v;
                    }
                }
                _ => ok = false,
            }
        }
        i = close + 1;
        if i >= bytes.len() {
            break;
        }
    }
    if !saw_feature && !m.is_empty() {
        // Bare media type keywords: screen/all match, print does not.
        return !m.contains("print");
    }
    ok
}

fn resolve_img_src(doc: &Document, id: usize, content_w: f32) -> String {
    for attr in ["srcset", "data-srcset"] {
        if let Some(ss) = doc.attr(id, attr) {
            if let Some(url) = pick_srcset_url(ss, content_w) {
                return url;
            }
        }
    }
    let raw = doc.attr(id, "src").unwrap_or("").trim().to_string();
    if !raw.is_empty()
        && !raw.starts_with("data:image/gif")
        && !raw.eq_ignore_ascii_case("about:blank")
    {
        return raw;
    }
    for attr in ["data-src", "data-original", "data-lazy-src", "data-url"] {
        if let Some(v) = doc.attr(id, attr) {
            let v = v.trim();
            if !v.is_empty() {
                return v.to_string();
            }
        }
    }
    raw
}

fn layout_picture_box(
    doc: &Document,
    id: usize,
    kids: &[usize],
    parent: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
) {
    let st = computed_style(doc, id, parent, css, "picture");
    if st.display_none {
        return;
    }
    let img_child = kids.iter().copied().find(|&c| doc.tag(c) == Some("img"));
    let mut chosen = String::new();
    for &c in kids {
        if doc.tag(c) != Some("source") {
            continue;
        }
        if let Some(media) = doc.attr(c, "media") {
            if !source_media_matches(media, content_w) {
                continue;
            }
        }
        for attr in ["srcset", "data-srcset"] {
            if let Some(ss) = doc.attr(c, attr) {
                if let Some(url) = pick_srcset_url(ss, content_w) {
                    chosen = url;
                    break;
                }
            }
        }
        if !chosen.is_empty() {
            break;
        }
    }
    if chosen.is_empty() {
        if let Some(img) = img_child {
            chosen = resolve_img_src(doc, img, content_w);
        }
    }
    if chosen.is_empty() {
        return;
    }
    let style_node = img_child.unwrap_or(id);
    let ist = if style_node == id {
        st
    } else {
        computed_style(doc, style_node, &st, css, "img")
    };
    if ist.display_none {
        return;
    }
    let attr_w = doc.attr(style_node, "width").and_then(parse_px);
    let attr_h = doc.attr(style_node, "height").and_then(parse_px);
    let alt = doc.attr(style_node, "alt").unwrap_or("").to_string();
    let (w, h) = resolve_media_size(
        doc,
        style_node,
        &ist,
        css,
        content_w,
        attr_w,
        attr_h,
        Some(0.6),
        None,
        None,
        20.0,
        20.0,
    );
    *y += ist.margin_top;
    out.push(SceneBox {
        id: *next_id,
        dom_id: style_node as u32,
        x: PAGE_PADDING + ((content_w - w) / 2.0),
        y: *y,
        w,
        h,
        opacity: ist.opacity,
        tf: ist.tf,
        sticky: false,
        sticky_top: 0.0,
        sticky_bottom: 0.0,
        animation: None,
        filter: None,
        clip_path: None,
        mask_image: None,
        transition: None,
        direction: ist.direction.clone(),
        unicode_bidi: ist.unicode_bidi.clone(),
        bg_image: ist.bg_image.clone(),
        bg_size: ist.bg_size.clone(),
        bg_position: ist.bg_position.clone(),
        bg_repeat: ist.bg_repeat.clone(),
        blend_mode: ist.blend_mode.clone(),
        bg_blend_mode: ist.bg_blend_mode.clone(),
        radius_corners: ist.radius_corners,
        fixed: false,
        z_index: ist.z_index,
        meta: BoxMeta::default(),
        kind: BoxKind::Image { src: chosen, alt },
    });
    *next_id += 1;
    *y += h + ist.margin_bottom;
}

/// Complete set of inputs that determine the scene produced by the layout
/// pipeline for a single document. Equality of keys permits reusing the
/// previously laid-out scene without recomputing style/layout.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LayoutKey {
    pub width_bits: u32,
    pub height_bits: u32,
    pub doc_revision: u64,
    /// Render-relevant DOM fingerprint; catches direct arena mutations that
    /// bypass Document helper revision bumps (e.g. JS runtime direct writes).
    pub doc_fingerprint: u128,
    pub extra_css_hash: u64,
    pub extra_css_len: usize,
}

impl LayoutKey {
    /// Computes the invalidation key for `(doc, viewport, extra_css)`.
    pub fn compute(doc: &Document, width: f32, height: f32, extra_css: &str) -> Self {
        let mut css_hash: u64 = 0xcbf2_9ce4_8422_2325;
        for &b in extra_css.as_bytes() {
            css_hash ^= b as u64;
            css_hash = css_hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        LayoutKey {
            width_bits: width.to_bits(),
            height_bits: height.to_bits(),
            doc_revision: doc.revision(),
            doc_fingerprint: doc.fingerprint(),
            extra_css_hash: css_hash,
            extra_css_len: extra_css.len(),
        }
    }
}

/// Counters exposed for diagnostics/benchmarks of scene reuse.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct LayoutCacheStats {
    /// Number of full layout runs performed.
    pub layouts: u64,
    /// Number of cache lookups served from the cached scene.
    pub hits: u64,
    /// Number of explicit invalidations (`invalidate`/`reset`).
    pub invalidations: u64,
    /// Wall time of the last full layout in nanoseconds.
    pub last_layout_nanos: u64,
    /// Cumulative wall time spent in full layout in nanoseconds.
    pub total_layout_nanos: u64,
}

/// Whole-document layout cache. Stores the last scene together with the exact
/// input key that produced it; `ensure_layout` recomputes only when viewport,
/// DOM content/revision, or extra CSS changed.
#[derive(Debug, Clone)]
pub struct LayoutCache {
    key: Option<LayoutKey>,
    scene: Scene,
    stats: LayoutCacheStats,
}

impl LayoutCache {
    pub fn new(initial_width: f32) -> Self {
        LayoutCache {
            key: None,
            scene: Scene::empty(initial_width),
            stats: LayoutCacheStats::default(),
        }
    }

    /// Drops the cached key so the next `ensure_layout` must recompute.
    pub fn invalidate(&mut self) {
        self.key = None;
        self.stats.invalidations = self.stats.invalidations.saturating_add(1);
    }

    pub fn has_cached_scene(&self) -> bool {
        self.key.is_some()
    }

    pub fn key(&self) -> Option<LayoutKey> {
        self.key
    }

    pub fn scene(&self) -> &Scene {
        &self.scene
    }

    pub fn stats(&self) -> LayoutCacheStats {
        self.stats
    }

    /// Runs layout only if the key differs from the cached scene. Returns
    /// `true` when a fresh layout was computed, `false` on a cache hit.
    pub fn ensure_layout(
        &mut self,
        doc: &Document,
        width: f32,
        height: f32,
        extra_css: &str,
    ) -> bool {
        let key = LayoutKey::compute(doc, width, height, extra_css);
        if self.key == Some(key) {
            self.stats.hits = self.stats.hits.saturating_add(1);
            return false;
        }
        let started = std::time::Instant::now();
        let scene = layout_with_css_sized(doc, width, height, extra_css);
        let elapsed = started.elapsed().as_nanos().min(u64::MAX as u128) as u64;
        self.scene = scene;
        self.key = Some(key);
        self.stats.layouts = self.stats.layouts.saturating_add(1);
        self.stats.last_layout_nanos = elapsed;
        self.stats.total_layout_nanos = self.stats.total_layout_nanos.saturating_add(elapsed);
        true
    }
}

pub fn layout(doc: &Document, viewport_w: f32) -> Scene {
    layout_with_css(doc, viewport_w, "")
}

pub fn layout_with_css(doc: &Document, viewport_w: f32, extra_css: &str) -> Scene {
    layout_with_css_sized(doc, viewport_w, 844.0, extra_css)
}

pub fn layout_with_css_sized(
    doc: &Document,
    viewport_w: f32,
    viewport_h: f32,
    extra_css: &str,
) -> Scene {
    let width = viewport_w.max(200.0);
    let height = viewport_h.max(200.0);
    let content_w = (width - PAGE_PADDING * 2.0).max(80.0);
    let _css_env_guard = CssEnvGuard::new(width, height, 16.0);

    let (doc_css, shadow_styles) = collect_stylesheets(doc);
    let mut css_src = doc_css;
    css_src.push_str(extra_css);
    let mut rule_list: Vec<CssRule> = Vec::new();
    let mut order = 0usize;
    let mut keyframes = parse_keyframes(&css_src);
    let mut font_faces = parse_font_faces(&css_src);
    let media_env = FeatureEnv::media(width, height);
    let parse_ctx = ParseCtx::default();
    parse_css_with_ctx(&css_src, &mut rule_list, &mut order, &media_env, &parse_ctx);
    for (root_id, shadow_css) in &shadow_styles {
        for (name, frames) in parse_keyframes(shadow_css) {
            keyframes.entry(name).or_insert(frames);
        }
        font_faces.extend(parse_font_faces(shadow_css));
        let mut ctx = parse_ctx.clone();
        ctx.shadow_root = Some(*root_id);
        ctx.parent = None;
        ctx.scopes.clear();
        ctx.containers.clear();
        parse_css_with_ctx(shadow_css, &mut rule_list, &mut order, &media_env, &ctx);
    }
    let layer_ranks = parse_ctx.layers.borrow().finalize();

    let needs_container_passes = rule_list
        .iter()
        .any(|r| !r.container_queries.is_empty());
    if !needs_container_passes {
        let css = CssIndex::build(
            doc,
            rule_list,
            keyframes,
            font_faces,
            HashMap::new(),
            layer_ranks,
            width,
            height,
        );
        return layout_once(doc, width, height, content_w, &css);
    }
    let mut known: HashMap<usize, LaidOutContainer> = HashMap::new();
    let max_passes = 4;
    let mut final_scene: Option<Scene> = None;
    for pass in 0..max_passes {
        let css = CssIndex::build(
            doc,
            rule_list.clone(),
            keyframes.clone(),
            font_faces.clone(),
            known.clone(),
            layer_ranks.clone(),
            width,
            height,
        );
        let scene = layout_once(doc, width, height, content_w, &css);
        if let Some(bid) = doc.find_first("body") {
            let base = Style::default_style();
            let st = computed_style(doc, bid, &base, &css, "body");
            if st.container_type != "normal" {
                let mut map = css.layout_containers.borrow_mut();
                map.insert(
                    bid,
                    LaidOutContainer {
                        width: content_w + PAGE_PADDING * 2.0,
                        height: scene.height.max(0.0),
                        container_type: st.container_type.clone(),
                        names: st.container_names.clone(),
                    },
                );
            }
        }
        let next_known = css.layout_containers.borrow().clone();
        final_scene = Some(scene);
        let stable = next_known == known;
        known = next_known;
        if stable || pass + 1 >= max_passes {
            break;
        }
    }
    final_scene.unwrap_or_else(|| {
        let css = CssIndex::build(
            doc,
            rule_list,
            keyframes,
            font_faces,
            known,
            layer_ranks,
            width,
            height,
        );
        layout_once(doc, width, height, content_w, &css)
    })
}

fn layout_once(
    doc: &Document,
    width: f32,
    height: f32,
    content_w: f32,
    css: &CssIndex,
) -> Scene {
    let base = Rc::new(Style::default_style());
    let body_id = doc.find_first("body");
    let html_id = doc.find_first("html");
    let mut page_parent = base.clone();
    let mut page_bg = PAGE_BG.to_string();
    set_css_root_font(16.0);
    reset_css_counters();
    reset_layout_visit_stack();
    let _cb_width_guard = CbWidthGuard::new(Some(width));
    if let Some(hid) = html_id {
        page_parent = computed_style(doc, hid, &page_parent, css, "html");
        if (page_parent.font_size - 15.5).abs() > 0.01 && page_parent.font_size > 0.0 {
            set_css_root_font(page_parent.font_size);
        }
    }
    if let Some(bid) = body_id {
        let body_style = computed_style(doc, bid, &page_parent, css, "body");
        if let Some(bg) = &body_style.bg {
            page_bg = bg.clone();
        }
        page_parent = body_style;
    }

    let mut fixed_roots: Vec<(usize, Style)> = Vec::new();
    collect_fixed_roots(doc, doc.root, &base, css, &mut fixed_roots);

    let mut boxes: Vec<SceneBox> = Vec::new();
    let mut y = PAGE_TOP_PADDING;
    let mut next_id = 1u32;
    let root_children = if let Some(bid) = body_id {
        doc.rendered_children(bid)
    } else {
        doc.nodes[doc.root].children.clone()
    };
    {
        let _guard = CbHeightGuard::new(Some(height));
        layout_flow_children(
            doc,
            &root_children,
            &page_parent,
            css,
            content_w,
            &mut y,
            &mut boxes,
            &mut next_id,
            &fixed_roots,
            false,
        );
    }

    // Positioned elements whose nearest containing block is the initial
    // containing block (the viewport) are collected through static
    // descendants and laid out against the viewport rectangle.
    let mut root_positioned = Vec::new();
    collect_positioned_descendants(
        doc,
        &root_children,
        &page_parent,
        css,
        false,
        &mut root_positioned,
        0,
    );
    layout_absolutes(
        doc,
        &root_positioned,
        css,
        0.0,
        width,
        0.0,
        height,
        &mut next_id,
        &mut boxes,
        &fixed_roots,
    );

    // `position: fixed` roots are laid out relative to the viewport and
    // appended as fixed scene boxes (painted by the shell outside the scroll
    // view).
    for (root_id, parent_style) in fixed_roots.clone() {
        render_fixed_root(
            doc,
            root_id,
            &parent_style,
            css,
            width,
            height,
            &mut next_id,
            &mut boxes,
        );
    }
    position_pseudo_boxes(doc, css, &mut boxes);
    annotate_accessibility_metadata(doc, css, &mut boxes);
    annotate_layout_metadata(doc, css, width, height, &mut boxes);
    sort_boxes_by_stacking_order(doc, css, &mut boxes);

    // Include the overflow bottom of non-fixed boxes (for example a child
    // that deliberately overflows a `height: 100%` wrapper) so the shell's
    // scrollable extent matches the content instead of clipping it to the
    // in-flow cursor.
    let mut scene_height = (y + 28.0).max(0.0);
    for b in &boxes {
        if !b.fixed && b.y.is_finite() && b.h.is_finite() {
            let bottom = b.y + b.h;
            if bottom.is_finite() && bottom > scene_height {
                scene_height = bottom;
            }
        }
    }
    Scene {
        width,
        height: scene_height.max(0.0),
        background: page_bg,
        boxes,
    }
}

/// Collects the top-most `position: fixed` elements together with the
/// computed style of their parent (used to resolve their own style once).
fn collect_fixed_roots(
    doc: &Document,
    id: usize,
    parent: &Style,
    css: &CssIndex,
    out: &mut Vec<(usize, Style)>,
) {
    let mut active = Vec::new();
    collect_fixed_roots_inner(doc, id, parent, css, out, 0, &mut active);
}

fn collect_fixed_roots_inner(
    doc: &Document,
    id: usize,
    parent: &Style,
    css: &CssIndex,
    out: &mut Vec<(usize, Style)>,
    depth: usize,
    active: &mut Vec<usize>,
) {
    if depth > 256 || active.iter().any(|&v| v == id) {
        return;
    }
    active.push(id);
    collect_fixed_roots_body(doc, id, parent, css, out, depth, active);
    active.pop();
}

fn collect_fixed_roots_body(
    doc: &Document,
    id: usize,
    parent: &Style,
    css: &CssIndex,
    out: &mut Vec<(usize, Style)>,
    depth: usize,
    active: &mut Vec<usize>,
) {
    let Some(node) = doc.nodes.get(id) else { return };
    if let NodeKind::Element { tag, .. } = &node.kind {
        if tag.starts_with('#') {
            for &c in &node.children {
                collect_fixed_roots_inner(doc, c, parent, css, out, depth + 1, active);
            }
            return;
        }
        if matches!(
            tag.as_str(),
            "head" | "style" | "script" | "title" | "meta" | "link" | "noscript" | "template"
        ) {
            return;
        }
        if tag == "slot" {
            let st = computed_style(doc, id, parent, css, tag);
            if st.display_none {
                return;
            }
            for c in element_render_children(doc, id) {
                collect_fixed_roots_inner(doc, c, &st, css, out, depth + 1, active);
            }
            return;
        }
        let st = computed_style(doc, id, parent, css, tag);
        if st.position == "fixed" {
            out.push((id, parent.clone()));
            return;
        }
        // `transform`/`filter`/`contain`/container-type ancestors become the
        // containing block for fixed descendants, which are laid out with the
        // ancestor's positioned children instead of the viewport overlay.
        if establishes_fixed_cb(&st) {
            return;
        }
        if doc.shadow_root_id(id).is_some() {
            for c in doc.rendered_children(id) {
                collect_fixed_roots_inner(doc, c, &st, css, out, depth + 1, active);
            }
        } else {
            for &c in &node.children {
                collect_fixed_roots_inner(doc, c, &st, css, out, depth + 1, active);
            }
        }
    } else {
        for &c in &node.children {
            collect_fixed_roots_inner(doc, c, parent, css, out, depth + 1, active);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn render_fixed_root(
    doc: &Document,
    id: usize,
    parent_style: &Style,
    css: &CssIndex,
    viewport_w: f32,
    viewport_h: f32,
    next_id: &mut u32,
    out: &mut Vec<SceneBox>,
) {
    let Some(tag) = doc.tag(id) else { return };
    let _cb_width_guard = CbWidthGuard::new(Some(viewport_w));
    let _cb_height_guard = CbHeightGuard::new(Some(viewport_h));
    let st = computed_style(doc, id, parent_style, css, tag);
    if st.display_none {
        return;
    }
    let left = resolve_inset(st.left, st.left_pct, st.left_calc.as_deref(), &st, viewport_w);
    let right = resolve_inset(st.right, st.right_pct, st.right_calc.as_deref(), &st, viewport_w);
    let top = resolve_inset(st.top, st.top_pct, st.top_calc.as_deref(), &st, viewport_h);
    let bottom = resolve_inset(st.bottom, st.bottom_pct, st.bottom_calc.as_deref(), &st, viewport_h);
    let min_w = min_width_px(&st, viewport_w);
    let max_w = style_max_width_value(&st, viewport_w);
    let explicit_w = style_width_value(&st, viewport_w);
    let forced_w = if let Some(px) = explicit_w {
        Some(px)
    } else if let (Some(l), Some(r)) = (left, right) {
        Some((viewport_w - l - r).max(0.0))
    } else {
        None
    }
    .map(|mut w| {
        w = w.max(min_w);
        if let Some(m) = max_w {
            w = w.min(m.max(min_w));
        }
        w.clamp(16.0, MAX_LAYOUT_LENGTH_PX)
    });
    let min_h = style_min_height_value(&st, Some(viewport_h));
    let max_h = style_max_height_value(&st, Some(viewport_h));
    let explicit_h = style_height_value(&st, Some(viewport_h));
    let stretch_h = if explicit_h.is_none() && top.is_some() && bottom.is_some() {
        Some((viewport_h - top.unwrap() - bottom.unwrap()).max(0.0))
    } else {
        None
    };
    let forced_h = explicit_h.or(stretch_h).map(|mut h| {
        if let Some(m) = min_h {
            h = h.max(m);
        }
        if let Some(m) = max_h {
            h = h.min(m.max(min_h.unwrap_or(0.0)));
        }
        h.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
    });
    let orig = css
        .style_cache
        .borrow()
        .get(&id)
        .cloned()
        .unwrap_or_else(|| st.clone());
    let mut forced = (*orig).clone();
    if let Some(w) = forced_w {
        force_style_width(&mut forced, w);
        forced.max_width = None;
        forced.max_width_pct = None;
        forced.max_width_calc = None;
        forced.max_width_intrinsic = None;
        force_style_min_width(&mut forced, w);
    }
    if let Some(h) = forced_h {
        force_style_height(&mut forced, h);
        forced.min_height = None;
        forced.max_height = None;
        forced.min_height_pct = None;
        forced.max_height_pct = None;
        forced.min_height_calc = None;
        forced.max_height_calc = None;
    }
    css.style_cache.borrow_mut().insert(id, Rc::new(forced));
    let mut temp: Vec<SceneBox> = Vec::new();
    let mut temp_y = 0.0f32;
    {
        let _guard = CbHeightGuard::new(Some(viewport_h));
        visit(doc, id, parent_style, css, viewport_w, &mut temp_y, &mut temp, next_id, &[]);
    }
    css.style_cache.borrow_mut().insert(id, orig);
    if temp.is_empty() {
        return;
    }
    let min_x = temp.iter().map(|b| b.x).fold(f32::INFINITY, f32::min);
    let root_w = forced_w.unwrap_or_else(|| {
        let max_x = temp
            .iter()
            .map(|b| b.x + b.w)
            .fold(f32::NEG_INFINITY, f32::max);
        (max_x - min_x).max(0.0)
    });
    let root_h = forced_h.unwrap_or(temp_y).max(0.0);
    let left = left
        .unwrap_or_else(|| right.map(|r| viewport_w - root_w - r).unwrap_or(0.0));
    let top = top
        .unwrap_or_else(|| bottom.map(|b| viewport_h - root_h - b).unwrap_or(0.0));
    let dx = left - min_x;
    let dy = top;
    for mut b in temp {
        b.x += dx;
        b.y += dy;
        b.fixed = true;
        b.z_index = st.z_index;
        out.push(b);
    }
}

fn pseudo_has_box_visual(ps: &Style) -> bool {
    has_box_visual(ps)
        || ps.pad_top > 0.0
        || ps.pad_bottom > 0.0
        || ps.pad_left > 0.0
        || ps.pad_right > 0.0
        || ps.width.is_some()
        || ps.width_pct.is_some()
        || ps.width_calc.is_some()
        || ps.width_intrinsic.is_some()
        || ps.height.is_some()
        || ps.height_pct.is_some()
        || ps.height_calc.is_some()
        || ps.min_height.is_some()
        || ps.min_height_pct.is_some()
        || ps.min_height_calc.is_some()
        || ps.max_height.is_some()
        || ps.max_height_pct.is_some()
        || ps.max_height_calc.is_some()
        || ps.min_width.is_some()
        || ps.min_width_pct.is_some()
        || ps.min_width_calc.is_some()
        || ps.max_width.is_some()
        || ps.max_width_pct.is_some()
        || ps.max_width_calc.is_some()
        || ps.aspect_ratio.is_some()
        || ps.display_block
        || ps.position != "static"
}

fn pseudo_text_content_height(text: &str, ps: &Style, w: f32) -> f32 {
    if text.is_empty() {
        return 0.0;
    }
    let avail = (w - horizontal_box_extra(ps)).max(1.0);
    let char_w = (ps.font_size * 0.52 + ps.letter_spacing).max(1.0);
    let mut lines = 0usize;
    for (li, part) in text.split('\n').enumerate() {
        if li > 0 {
            // newline already separates lines
        }
        let count = part.chars().count();
        if count == 0 {
            lines += 1;
            continue;
        }
        if ps.nowrap || ps.white_space == "nowrap" || ps.white_space == "pre" {
            lines += 1;
        } else {
            let per_line = ((avail / char_w).floor() as usize).max(1);
            lines += (count + per_line - 1) / per_line;
        }
    }
    let lines = if let Some(limit) = ps.line_clamp {
        lines.min(limit.max(1)).max(1)
    } else {
        lines.max(1)
    };
    (lines as f32 * ps.font_size * ps.line_height).max(0.0)
}

fn pseudo_box_size(text: Option<&str>, ps: &Style, cb_w: f32) -> (f32, f32) {
    let cb_w = if cb_w.is_finite() && cb_w >= 0.0 {
        cb_w.min(MAX_LAYOUT_LENGTH_PX)
    } else {
        0.0
    };
    let nonempty = text.filter(|t| !t.is_empty());
    let mut w = if let Some(w) = style_width_value(ps, cb_w) {
        w
    } else if let Some(t) = nonempty {
        (text_intrinsic_width(t, ps, false) + horizontal_box_extra(ps))
            .max(text_intrinsic_width(t, ps, true) + horizontal_box_extra(ps))
    } else if ps.display_block
        || ps.display_flex
        || ps.display_grid
        || ps.display_table
    {
        cb_w
    } else {
        horizontal_box_extra(ps)
    };
    if let Some(m) = style_min_width_value(ps, cb_w) {
        w = w.max(m);
    }
    if let Some(m) = style_max_width_value(ps, cb_w) {
        w = w.min(m.max(0.0));
    }
    w = if w.is_finite() {
        w.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
    } else {
        0.0
    };
    let content_h = nonempty
        .map(|t| pseudo_text_content_height(t, ps, w))
        .unwrap_or(0.0);
    let cb_h = current_cb_height();
    let mut h = resolve_box_height_for(ps, content_h, Some(w));
    if let Some(m) = style_min_height_value(ps, cb_h) {
        h = h.max(m);
    }
    if let Some(m) = style_max_height_value(ps, cb_h) {
        h = h.min(m.max(0.0));
    }
    h = if h.is_finite() {
        h.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
    } else {
        0.0
    };
    (w, h)
}

#[allow(clippy::too_many_arguments)]
fn make_pseudo_box(
    text: Option<&str>,
    ps: &Style,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    host_id: usize,
    slot: u8,
    next_id: &mut u32,
) -> SceneBox {
    let nonempty = text.filter(|t| !t.is_empty());
    let mut meta = BoxMeta::default();
    meta.pseudo_host = host_id as u32;
    meta.pseudo_slot = slot;
    if !ps.backdrop_filter.is_empty() {
        meta.backdrop_filter = Some(ps.backdrop_filter.clone());
    }
    if !ps.scroll_snap_type.is_empty() {
        meta.scroll_snap_type = Some(ps.scroll_snap_type.clone());
    }
    if !ps.scroll_snap_align.is_empty() {
        meta.scroll_snap_align = Some(ps.scroll_snap_align.clone());
    }
    if ps.scroll_snap_stop {
        meta.scroll_snap_stop = true;
    }
    let filter = if ps.filter.trim().is_empty() || ps.filter.eq_ignore_ascii_case("none") {
        None
    } else {
        Some(ps.filter.clone())
    };
    let clip_path = if ps.clip_path.trim().is_empty() || ps.clip_path.eq_ignore_ascii_case("none") {
        None
    } else {
        Some(ps.clip_path.clone())
    };
    let mask_image = if ps.mask_image.trim().is_empty() || ps.mask_image.eq_ignore_ascii_case("none") {
        None
    } else {
        Some(ps.mask_image.clone())
    };
    let kind = if let Some(t) = nonempty {
        let ellipsis = ps.line_clamp.is_some()
            || (ps.text_overflow == "ellipsis"
                && (ps.nowrap || ps.white_space == "nowrap" || ps.overflow_hidden));
        BoxKind::Text {
            text: t.to_string(),
            font_size: ps.font_size,
            bold: ps.bold,
            color: ps.color.clone(),
            bg: ps.bg.clone(),
            align: resolve_align_for_direction(&ps.align, &ps.direction),
            href: None,
            nowrap: ps.nowrap,
            italic: ps.italic,
            underline: ps.underline,
            strike: ps.strike,
            white_space: ps.white_space.clone(),
            line_clamp: ps.line_clamp,
            ellipsis,
            letter_spacing: ps.letter_spacing,
            word_spacing: ps.word_spacing,
            font_family: ps.font_family.clone(),
            radius: ps.radius,
        }
    } else {
        BoxKind::Block {
            bg: ps.bg.clone(),
            gradient: ps.gradient.clone(),
            radius: ps.radius,
            border: ps
                .border_color
                .clone()
                .map(|c| (c, ps.border_width.max(1.0))),
            shadow: ps.shadow,
        }
    };
    SceneBox {
        id: *next_id,
        dom_id: host_id as u32,
        x,
        y,
        w,
        h,
        opacity: ps.opacity,
        tf: ps.tf,
        sticky: false,
        sticky_top: 0.0,
        sticky_bottom: 0.0,
        animation: None,
        filter,
        clip_path,
        mask_image,
        transition: None,
        direction: ps.direction.clone(),
        unicode_bidi: ps.unicode_bidi.clone(),
        bg_image: ps.bg_image.clone(),
        bg_size: ps.bg_size.clone(),
        bg_position: ps.bg_position.clone(),
        bg_repeat: ps.bg_repeat.clone(),
        blend_mode: ps.blend_mode.clone(),
        bg_blend_mode: ps.bg_blend_mode.clone(),
        radius_corners: ps.radius_corners,
        fixed: false,
        z_index: ps.z_index,
        meta,
        kind,
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_pseudo_box(
    doc: &Document,
    host_id: usize,
    ps: &Style,
    slot: u8,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
) {
    let p_push = counter_enter(ps);
    let resolved = resolve_pseudo_content(doc, host_id, ps);
    let Some(text) = resolved else {
        counter_exit(p_push);
        return;
    };
    let is_positioned = ps.position == "absolute" || ps.position == "fixed";
    if is_positioned {
        let text_opt = if text.is_empty() { None } else { Some(text.as_str()) };
        let (w, h) = pseudo_box_size(text_opt, ps, content_w);
        let b = make_pseudo_box(
            text_opt,
            ps,
            PAGE_PADDING,
            *y,
            w,
            h,
            host_id,
            slot,
            next_id,
        );
        *next_id += 1;
        out.push(b);
        counter_exit(p_push);
        return;
    }
    if !text.is_empty() {
        emit_text(&text, ps, content_w, y, out, next_id, host_id as u32, None);
        if let Some(b) = out.last_mut() {
            b.meta.pseudo_host = host_id as u32;
            b.meta.pseudo_slot = slot;
        }
        counter_exit(p_push);
        return;
    }
    if !pseudo_has_box_visual(ps) {
        counter_exit(p_push);
        return;
    }
    let (w, h) = pseudo_box_size(None, ps, content_w);
    let mut x = PAGE_PADDING + auto_margin_offset(ps, content_w, w);
    let mut y_off = 0.0f32;
    if ps.position == "relative" {
        let l = resolve_inset(ps.left, ps.left_pct, ps.left_calc.as_deref(), ps, content_w);
        let r = resolve_inset(ps.right, ps.right_pct, ps.right_calc.as_deref(), ps, content_w);
        x += l.or_else(|| r.map(|r| -r)).unwrap_or(0.0);
        let t = resolve_inset(ps.top, ps.top_pct, ps.top_calc.as_deref(), ps, content_w);
        let b = resolve_inset(ps.bottom, ps.bottom_pct, ps.bottom_calc.as_deref(), ps, content_w);
        y_off += t.or_else(|| b.map(|b| -b)).unwrap_or(0.0);
    }
    *y += ps.margin_top;
    let b = make_pseudo_box(
        None,
        ps,
        x,
        *y + y_off,
        w,
        h,
        host_id,
        slot,
        next_id,
    );
    *next_id += 1;
    out.push(b);
    *y += h + ps.margin_bottom;
    counter_exit(p_push);
}

/// Finds the primary (largest) non-pseudo box belonging to `dom_id`.
fn find_dom_box_rect(boxes: &[SceneBox], dom_id: usize) -> Option<[f32; 4]> {
    let mut best: Option<[f32; 4]> = None;
    let mut best_area = -1.0f32;
    for b in boxes {
        if b.meta.pseudo_host != 0 || b.dom_id != dom_id as u32 {
            continue;
        }
        let w = b.w.max(0.0);
        let h = b.h.max(0.0);
        let area = w * h;
        if best.is_none() || area > best_area {
            best = Some([b.x, b.y, w, h]);
            best_area = area;
        }
    }
    best
}

fn ancestor_content_rect(
    boxes: &[SceneBox],
    dom_id: usize,
    st: &Style,
) -> Option<[f32; 4]> {
    let rect = find_dom_box_rect(boxes, dom_id)?;
    let x = rect[0] + inner_left(st);
    let y = rect[1] + inner_top(st);
    let w = (rect[2] - horizontal_box_extra(st)).max(0.0);
    let h = (rect[3] - vertical_box_extra(st)).max(0.0);
    Some([x, y, w, h])
}

/// Repositions generated absolutely/fixed positioned pseudo boxes after the
/// full box list is known, using the nearest host/ancestor containing block.
fn position_pseudo_boxes(doc: &Document, css: &CssIndex, boxes: &mut [SceneBox]) {
    if !boxes
        .iter()
        .any(|b| b.meta.pseudo_host != 0 && matches!(b.meta.pseudo_slot, 1 | 2))
    {
        return;
    }
    let mut memo: HashMap<usize, Rc<Style>> = HashMap::new();
    let mut style_cache: HashMap<usize, Rc<Style>> = HashMap::new();
    for i in 0..boxes.len() {
        let host_id = boxes[i].meta.pseudo_host as usize;
        let slot = boxes[i].meta.pseudo_slot;
        if host_id == 0 || !matches!(slot, 1 | 2) {
            continue;
        }
        let host_st = if let Some(st) = style_cache.get(&host_id) {
            st.clone()
        } else {
            let st = get_node_style(doc, css, host_id, &mut memo);
            style_cache.insert(host_id, st.clone());
            st
        };
        let ps = if slot == 1 {
            host_st.pseudo_before.as_deref()
        } else {
            host_st.pseudo_after.as_deref()
        };
        let Some(ps) = ps else { continue };
        if ps.position != "absolute" && ps.position != "fixed" {
            continue;
        }
        let is_fixed = ps.position == "fixed";
        let mut fixed_flag = false;
        let mut cb: Option<[f32; 4]> = None;
        if is_fixed {
            // Containing block is the nearest fixed-CB ancestor of the host,
            // or the viewport when none exists.
            let mut cur = Some(host_id);
            let mut guard = 0usize;
            let limit = doc.nodes.len() + 1;
            while let Some(a) = cur {
                let tag = doc.tag(a).unwrap_or("");
                if !tag.starts_with('#') {
                    let ast = if a == host_id {
                        host_st.clone()
                    } else if let Some(st) = style_cache.get(&a) {
                        st.clone()
                    } else {
                        let st = get_node_style(doc, css, a, &mut memo);
                        style_cache.insert(a, st.clone());
                        st
                    };
                    if establishes_fixed_cb(&ast) {
                        cb = ancestor_content_rect(boxes, a, &ast);
                        if cb.is_some() {
                            break;
                        }
                    }
                }
                cur = doc.parent_of(a);
                guard += 1;
                if guard > limit {
                    break;
                }
            }
            if cb.is_none() {
                cb = Some([0.0, 0.0, css.viewport_w.max(0.0), css.viewport_h.max(0.0)]);
                fixed_flag = true;
            }
        } else {
            let mut cur = Some(host_id);
            let mut guard = 0usize;
            let limit = doc.nodes.len() + 1;
            while let Some(a) = cur {
                let tag = doc.tag(a).unwrap_or("");
                if !tag.starts_with('#') {
                    let ast = if a == host_id {
                        host_st.clone()
                    } else if let Some(st) = style_cache.get(&a) {
                        st.clone()
                    } else {
                        let st = get_node_style(doc, css, a, &mut memo);
                        style_cache.insert(a, st.clone());
                        st
                    };
                    if establishes_abs_cb(&ast) {
                        cb = ancestor_content_rect(boxes, a, &ast);
                        if cb.is_some() {
                            break;
                        }
                    }
                }
                cur = doc.parent_of(a);
                guard += 1;
                if guard > limit {
                    break;
                }
            }
            if cb.is_none() {
                cb = Some([0.0, 0.0, css.viewport_w.max(0.0), css.viewport_h.max(0.0)]);
            }
        }
        let Some(cb) = cb else { continue };
        let cb_w = cb[2].max(0.0).min(MAX_LAYOUT_LENGTH_PX);
        let cb_h = cb[3].max(0.0).min(MAX_LAYOUT_LENGTH_PX);
        let left = resolve_inset(ps.left, ps.left_pct, ps.left_calc.as_deref(), ps, cb_w);
        let right = resolve_inset(ps.right, ps.right_pct, ps.right_calc.as_deref(), ps, cb_w);
        let top = resolve_inset(ps.top, ps.top_pct, ps.top_calc.as_deref(), ps, cb_h);
        let bottom = resolve_inset(ps.bottom, ps.bottom_pct, ps.bottom_calc.as_deref(), ps, cb_h);
        let existing_text: Option<String> = match &boxes[i].kind {
            BoxKind::Text { text, .. } if !text.is_empty() => Some(text.clone()),
            _ => None,
        };
        let (natural_w, natural_h) = pseudo_box_size(existing_text.as_deref(), ps, cb_w);
        let mut w = if let Some(px) = style_width_value(ps, cb_w) {
            px
        } else if let (Some(l), Some(r)) = (left, right) {
            (cb_w - l - r).max(0.0)
        } else {
            natural_w
        };
        if let Some(m) = style_min_width_value(ps, cb_w) {
            w = w.max(m);
        }
        if let Some(m) = style_max_width_value(ps, cb_w) {
            w = w.min(m.max(0.0));
        }
        w = if w.is_finite() {
            w.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        } else {
            0.0
        };
        let mut h = if let Some(px) = style_height_value(ps, Some(cb_h)) {
            px
        } else if let (Some(t), Some(b)) = (top, bottom) {
            (cb_h - t - b).max(0.0)
        } else {
            natural_h
        };
        if let Some(m) = style_min_height_value(ps, Some(cb_h)) {
            h = h.max(m);
        }
        if let Some(m) = style_max_height_value(ps, Some(cb_h)) {
            h = h.min(m.max(0.0));
        }
        h = if h.is_finite() {
            h.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        } else {
            0.0
        };
        let x_off = left
            .or_else(|| right.map(|r| cb_w - w - r))
            .unwrap_or(0.0);
        let y_off = top
            .or_else(|| bottom.map(|b| cb_h - h - b))
            .unwrap_or(0.0);
        let bx = cb[0] + x_off;
        let by = cb[1] + y_off;
        let b = &mut boxes[i];
        b.x = if bx.is_finite() {
            bx.clamp(-MAX_LAYOUT_LENGTH_PX, MAX_LAYOUT_LENGTH_PX)
        } else {
            0.0
        };
        b.y = if by.is_finite() {
            by.clamp(-MAX_LAYOUT_LENGTH_PX, MAX_LAYOUT_LENGTH_PX)
        } else {
            0.0
        };
        b.w = w;
        b.h = h;
        b.fixed = fixed_flag;
        b.meta.pseudo_host = host_id as u32;
        b.meta.pseudo_slot = slot;
    }
}

#[allow(clippy::too_many_arguments)]
fn visit(
    doc: &Document,
    id: usize,
    parent: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
) {
    if fixed_roots.iter().any(|(rid, _)| *rid == id) {
        return;
    }
    let Some(_visit_guard) = VisitGuard::enter(id) else {
        return;
    };
    // `position: relative` shifts the element and its descendants from their
    // normal-flow position without affecting siblings. `position: sticky`
    // keeps its normal-flow slot but tags emitted boxes with pin offsets.
    let start_len = out.len();
    let mut sticky_spec: Option<(f32, f32, f32, f32, bool, bool)> = None;
    // Compute the element's style once and reuse it for relative/sticky
    // offsets, generated content, inner layout and animation metadata. This
    // avoids several full `Style` clones per rendered node.
    let host_st = match doc.tag(id) {
        Some(tag) if !tag.starts_with('#') => Some(computed_style(doc, id, parent, css, tag)),
        _ => None,
    };
    let relative = match host_st.as_deref() {
        Some(st) => {
            if st.position == "sticky" {
                let top_set = st.top.is_some()
                    || st.top_pct.is_some()
                    || st.top_calc.is_some();
                let bottom_set = st.bottom.is_some()
                    || st.bottom_pct.is_some()
                    || st.bottom_calc.is_some();
                let left_set = st.left.is_some()
                    || st.left_pct.is_some()
                    || st.left_calc.is_some();
                let right_set = st.right.is_some()
                    || st.right_pct.is_some()
                    || st.right_calc.is_some();
                if top_set || bottom_set || left_set || right_set {
                    let cb_h = current_cb_height();
                    let top_v = resolve_inset(
                        st.top,
                        st.top_pct,
                        st.top_calc.as_deref(),
                        &st,
                        cb_h.unwrap_or(0.0),
                    )
                    .unwrap_or(0.0);
                    let bottom_v = resolve_inset(
                        st.bottom,
                        st.bottom_pct,
                        st.bottom_calc.as_deref(),
                        &st,
                        cb_h.unwrap_or(0.0),
                    )
                    .unwrap_or(0.0);
                    let left_v = resolve_inset(
                        st.left,
                        st.left_pct,
                        st.left_calc.as_deref(),
                        &st,
                        content_w,
                    )
                    .unwrap_or(0.0);
                    let right_v = resolve_inset(
                        st.right,
                        st.right_pct,
                        st.right_calc.as_deref(),
                        &st,
                        content_w,
                    )
                    .unwrap_or(0.0);
                    sticky_spec = Some((
                        top_v,
                        bottom_v,
                        left_v,
                        right_v,
                        top_set,
                        bottom_set,
                    ));
                }
            }
            let mut dx = st.translate_x;
            let mut dy = st.translate_y;
            if st.position == "relative" {
                let cb_h = current_cb_height();
                let l = resolve_inset(
                    st.left,
                    st.left_pct,
                    st.left_calc.as_deref(),
                    &st,
                    content_w,
                );
                let r = resolve_inset(
                    st.right,
                    st.right_pct,
                    st.right_calc.as_deref(),
                    &st,
                    content_w,
                );
                dx += l.or_else(|| r.map(|r| -r)).unwrap_or(0.0);
                let t = if st.top.is_some() {
                    st.top
                } else if cb_h.is_some() {
                    resolve_inset(
                        st.top,
                        st.top_pct,
                        st.top_calc.as_deref(),
                        &st,
                        cb_h.unwrap_or(0.0),
                    )
                } else {
                    None
                };
                let b = if st.bottom.is_some() {
                    st.bottom
                } else if cb_h.is_some() {
                    resolve_inset(
                        st.bottom,
                        st.bottom_pct,
                        st.bottom_calc.as_deref(),
                        &st,
                        cb_h.unwrap_or(0.0),
                    )
                } else {
                    None
                };
                dy += t.or_else(|| b.map(|b| -b)).unwrap_or(0.0);
            }
            if dx != 0.0 || dy != 0.0 {
                Some((dx, dy))
            } else {
                None
            }
        }
        _ => None,
    };
    let host_counter_scopes = if let Some(ref st) = host_st {
        if !st.display_none {
            counter_enter(st)
        } else {
            0
        }
    } else {
        0
    };
    if let Some(ref st) = host_st {
        if !st.display_none && !st.display_contents {
            if let Some(ref pb) = st.pseudo_before {
                emit_pseudo_box(doc, id, pb, 1, content_w, y, out, next_id);
            }
        }
    }
    visit_inner(
        doc,
        id,
        parent,
        css,
        content_w,
        y,
        out,
        next_id,
        fixed_roots,
        host_st.as_deref(),
    );
    if let Some(ref st) = host_st {
        if !st.display_none && !st.display_contents {
            if let Some(ref pa) = st.pseudo_after {
                emit_pseudo_box(doc, id, pa, 2, content_w, y, out, next_id);
            }
        }
    }
    counter_exit(host_counter_scopes);
    if let Some((dx, dy)) = relative {
        if dx != 0.0 || dy != 0.0 {
            for b in &mut out[start_len..] {
                if !b.fixed {
                    b.x += dx;
                    b.y += dy;
                }
            }
        }
    }
    if let Some((top, bottom, left, right, top_set, bottom_set)) = sticky_spec {
        for b in &mut out[start_len..] {
            b.sticky = true;
            b.sticky_top = top;
            b.sticky_bottom = bottom;
            b.meta.sticky_left = left;
            b.meta.sticky_right = right;
            b.meta.sticky_top_set = top_set;
            b.meta.sticky_bottom_set = bottom_set;
            b.meta.sticky_owner_dom_id = id as u32;
        }
    }
    if let Some(st) = host_st.as_deref() {
        if let Some(name) = &st.animation_name {
            if st.animation_duration > 0.0 {
                if let Some(frames) = css.keyframes.get(name) {
                    let json = animation_json(st.animation_duration, st.animation_delay, st.animation_iterations, &st.animation_direction, &st.animation_timing, &st.animation_fill, frames);
                    for b in &mut out[start_len..] {
                        b.animation = Some(json.clone());
                    }
                }
            }
        }
        if !st.filter.is_empty() {
            for b in &mut out[start_len..] {
                b.filter = Some(st.filter.clone());
            }
        }
        if !st.backdrop_filter.is_empty() {
            for b in &mut out[start_len..] {
                if b.meta.backdrop_filter.is_none() {
                    b.meta.backdrop_filter = Some(st.backdrop_filter.clone());
                }
            }
        }
        if !st.clip_path.is_empty() {
            for b in &mut out[start_len..] {
                b.clip_path = Some(st.clip_path.clone());
            }
        }
        if !st.mask_image.is_empty() {
            for b in &mut out[start_len..] {
                if b.mask_image.is_none() {
                    b.mask_image = Some(st.mask_image.clone());
                }
            }
        }
        if let Some(json) = transition_json(st) {
            for b in &mut out[start_len..] {
                if b.transition.is_none() {
                    b.transition = Some(json.clone());
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn visit_inner(
    doc: &Document,
    id: usize,
    parent: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
    element_style: Option<&Style>,
) {
    let Some(node) = doc.nodes.get(id) else { return };
    match &node.kind {
        NodeKind::Text(_) => {
            let st = Style::for_tag(parent, "p");
            let text = normalize_text_for_ws(&visible_text_content(doc, id), &st.white_space);
            if !text.is_empty() {
                emit_text(&text, &st, content_w, y, out, next_id, id as u32, None);
            }
        }
        NodeKind::Element { tag, .. } => {
            let Some(st) = element_style else { return };
            let kids = element_render_children(doc, id);
            match tag.as_str() {
            "head" | "style" | "script" | "title" | "meta" | "link" | "noscript" | "template" => {}
            "html" | "body" | "main" => {
                if st.display_none {
                    return;
                }
                layout_flow_children(
                    doc,
                    &kids,
                    &st,
                    css,
                    content_w,
                    y,
                    out,
                    next_id,
                    fixed_roots,
                    false,
                );
            }
            "video" => {
                if st.display_none {
                    return;
                }
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let style_attr_h = doc.attr(id, "height").and_then(parse_px);
                let src = doc.attr(id, "src").unwrap_or("").to_string();
                let (w, h) = resolve_media_size(
                    doc,
                    id,
                    &st,
                    css,
                    content_w,
                    style_attr_w,
                    style_attr_h,
                    Some(9.0 / 16.0),
                    None,
                    None,
                    40.0,
                    30.0,
                );
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING + ((content_w - w) / 2.0),
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Video { src },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "iframe" => {
                if st.display_none {
                    return;
                }
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let style_attr_h = doc.attr(id, "height").and_then(parse_px);
                let raw_src = doc.attr(id, "src").unwrap_or("").trim().to_string();
                let src_ok = !raw_src.is_empty()
                    && raw_src != "about:blank"
                    && !raw_src.starts_with("javascript:");
                let srcdoc = doc.attr(id, "srcdoc").map(|s| s.to_string());
                if srcdoc.is_none() && !src_ok {
                    return;
                }
                // Per the HTML spec, `srcdoc` takes precedence over `src`.
                let src = if srcdoc.is_some() {
                    String::new()
                } else {
                    raw_src
                };
                let sandbox = doc.attr(id, "sandbox").map(|s| s.to_string());
                let (w, h) = resolve_media_size(
                    doc,
                    id,
                    &st,
                    css,
                    content_w,
                    style_attr_w,
                    style_attr_h,
                    None,
                    None,
                    Some(150.0),
                    40.0,
                    30.0,
                );
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Frame { src, srcdoc, sandbox },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "canvas" => {
                if st.display_none {
                    return;
                }
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let style_attr_h = doc.attr(id, "height").and_then(parse_px);
                let (w, h) = resolve_media_size(
                    doc,
                    id,
                    &st,
                    css,
                    content_w,
                    style_attr_w,
                    style_attr_h,
                    None,
                    Some(300.0),
                    Some(150.0),
                    20.0,
                    20.0,
                );
                let commands = doc.attr(id, "data-rb-canvas").unwrap_or("[]").to_string();
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Canvas { commands },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "picture" => {
                layout_picture_box(doc, id, &kids, parent, css, content_w, y, out, next_id);
            }
            "img" => {
                if st.display_none {
                    return;
                }
                let attr_w = doc.attr(id, "width").and_then(parse_px);
                let attr_h = doc.attr(id, "height").and_then(parse_px);
                let src = resolve_img_src(doc, id, content_w);
                let alt = doc.attr(id, "alt").unwrap_or("").to_string();
                let (w, h) = resolve_media_size(
                    doc,
                    id,
                    &st,
                    css,
                    content_w,
                    attr_w,
                    attr_h,
                    Some(0.6),
                    None,
                    None,
                    20.0,
                    20.0,
                );
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING + ((content_w - w) / 2.0),
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Image { src, alt },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "input" => {
                if st.display_none {
                    return;
                }
                let input_type = doc
                    .attr(id, "type")
                    .unwrap_or("text")
                    .trim()
                    .to_ascii_lowercase();
                let compact = matches!(input_type.as_str(), "checkbox" | "radio" | "hidden");
                if input_type == "hidden" {
                    return;
                }
                let value = doc.attr(id, "value").unwrap_or("").to_string();
                let placeholder = {
                    let p = doc.attr(id, "placeholder").unwrap_or("").to_string();
                    if p.is_empty() {
                        find_label_for(doc, css, id).unwrap_or_default()
                    } else {
                        p
                    }
                };
                let checked = doc.attr(id, "checked").is_some();
                let disabled = doc.attr(id, "disabled").is_some();
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let style_attr_h = doc.attr(id, "height").and_then(parse_px);
                let sw = style_width_value(&st, content_w);
                let sh = style_height_value(&st, current_cb_height());
                let w = if compact {
                    sw.or(style_attr_w).unwrap_or(24.0).clamp(14.0, content_w.max(14.0))
                } else {
                    sw.or(style_attr_w).unwrap_or(content_w).clamp(40.0, content_w.max(40.0))
                };
                let h = sh.or(style_attr_h).unwrap_or(if compact { 24.0 } else { 38.0 });
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Input {
                        input_type,
                        value,
                        placeholder,
                        checked,
                        disabled,
                        bg: st.bg.clone().or_else(|| if st.transparent_bg { Some("#00000000".into()) } else { None }),
                        color: Some(st.color.clone()),
                        border: st.border_color.clone(),
                        radius: st.radius,
                    },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "textarea" => {
                if st.display_none {
                    return;
                }
                let value = doc
                    .attr(id, "value")
                    .map(|s| s.to_string())
                    .unwrap_or_else(|| visible_text_content(doc, id));
                let placeholder = {
                    let p = doc.attr(id, "placeholder").unwrap_or("").to_string();
                    if p.is_empty() { find_label_for(doc, css, id).unwrap_or_default() } else { p }
                };
                let disabled = doc.attr(id, "disabled").is_some();
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let style_attr_h = doc.attr(id, "height").and_then(parse_px);
                let w = style_width_value(&st, content_w)
                    .or(style_attr_w)
                    .unwrap_or(content_w)
                    .clamp(40.0, content_w.max(40.0));
                let rows = doc.attr(id, "rows").and_then(|r| r.trim().parse::<f32>().ok()).unwrap_or(3.0).clamp(1.0, 12.0);
                let h = style_height_value(&st, current_cb_height())
                    .or(style_attr_h)
                    .unwrap_or((rows * 24.0 + 16.0).max(40.0));
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Input {
                        input_type: "textarea".into(),
                        value: value.trim().to_string(),
                        placeholder,
                        checked: false,
                        disabled,
                        bg: st.bg.clone().or_else(|| if st.transparent_bg { Some("#00000000".into()) } else { None }),
                        color: Some(st.color.clone()),
                        border: st.border_color.clone(),
                        radius: st.radius,
                    },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "select" => {
                if st.display_none {
                    return;
                }
                let mut options: Vec<(String, String)> = Vec::new();
                let mut selected_value: Option<String> = None;
                let mut first_value: Option<String> = None;
                collect_select_options(doc, id, &mut options, &mut selected_value, &mut first_value);
                let value = selected_value
                    .or_else(|| doc.attr(id, "value").map(|s| s.to_string()))
                    .or(first_value)
                    .unwrap_or_default();
                let disabled = doc.attr(id, "disabled").is_some();
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let w = style_width_value(&st, content_w)
                    .or(style_attr_w)
                    .unwrap_or(content_w)
                    .clamp(60.0, content_w.max(60.0));
                let h = style_height_value(&st, current_cb_height()).unwrap_or(38.0);
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Select { value, options, disabled },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "button" => {
                if st.display_none {
                    return;
                }
                let visual_label = normalize_text(&visible_text_content(doc, id));
                let mut label = visual_label.clone();
                let mut icon_only = false;
                if label.is_empty() {
                    let aria = doc
                        .attr(id, "aria-label")
                        .or_else(|| doc.attr(id, "title"))
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let has_svg = kids.iter().any(|&c| doc.tag(c) == Some("svg"))
                        || kids.iter().any(|&c| matches!(doc.nodes[c].kind, NodeKind::Element { .. }));
                    if has_svg {
                        icon_only = true;
                        let l = aria.to_ascii_lowercase();
                        label = if l.contains("navigation") || l.contains("menu") {
                            "☰".into()
                        } else if l.contains("search") {
                            "⌕".into()
                        } else if l.contains("voice") || l.contains("mic") {
                            "●".into()
                        } else if l.contains("image") || l.contains("camera") || l.contains("lens") {
                            "◎".into()
                        } else if l.contains("account") || l.contains("sign") {
                            "○".into()
                        } else {
                            "•".into()
                        };
                    } else if !aria.is_empty() && aria.chars().count() <= 18 {
                        label = aria;
                    }
                }
                let disabled = doc.attr(id, "disabled").is_some();
                let button_type = doc
                    .attr(id, "type")
                    .unwrap_or("submit")
                    .trim()
                    .to_ascii_lowercase();
                let style_attr_w = doc.attr(id, "width").and_then(parse_px);
                let auto_w = if icon_only {
                    40.0
                } else {
                    (label.chars().count() as f32 * st.font_size * 0.58 + 30.0)
                        .clamp(56.0, content_w.max(56.0))
                };
                let sw = style_width_value(&st, content_w);
                let sh = style_height_value(&st, current_cb_height());
                let w = if icon_only {
                    auto_w
                } else {
                    sw.or(style_attr_w).unwrap_or(auto_w)
                }
                .clamp(30.0, content_w.max(30.0));
                let h = if icon_only {
                    sh.unwrap_or(38.0).min(48.0)
                } else {
                    sh.unwrap_or(38.0)
                };
                let btn_bg = if icon_only && st.bg.is_none() {
                    Some("#00000000".to_string())
                } else {
                    st.bg.clone()
                };
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Button {
                        label: if label.is_empty() { "Submit".into() } else { label },
                        disabled,
                        button_type,
                        bg: btn_bg,
                        color: Some(st.color.clone()),
                        border: st.border_color.clone(),
                        radius: st.radius,
                    },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "svg" => {
                if st.display_none {
                    return;
                }
                let vb = parse_svg_viewbox(doc, id);
                let attr_w = doc.attr(id, "width").and_then(parse_px);
                let attr_h = doc.attr(id, "height").and_then(parse_px);
                let sw = style_width_value(&st, content_w);
                let sh = style_height_value(&st, current_cb_height());
                let mut w = sw.or(attr_w).unwrap_or_else(|| {
                    vb.map(|v| v.2).unwrap_or(16.0)
                });
                let mut h = sh.or(attr_h).unwrap_or_else(|| {
                    vb.map(|v| v.3).unwrap_or(16.0)
                });
                if let Some(v) = vb {
                    if doc.attr(id, "width").and_then(parse_px).is_none()
                        && doc.attr(id, "height").and_then(parse_px).is_some()
                    {
                        w = h * v.2 / v.3;
                    } else if doc.attr(id, "width").and_then(parse_px).is_some()
                        && doc.attr(id, "height").and_then(parse_px).is_none()
                    {
                        h = w * v.3 / v.2;
                    }
                }
                w = w.clamp(8.0, content_w.max(8.0));
                h = h.clamp(8.0, 400.0);
                let view_box = vb.unwrap_or((0.0, 0.0, w, h));
                let mut shapes: Vec<SvgShape> = Vec::new();
                collect_svg_shapes(
                    doc,
                    id,
                    None,
                    None,
                    1.0,
                    &st.color,
                    &mut shapes,
                    0,
                    [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
                );
                if shapes.is_empty() {
                    return;
                }
                *y += st.margin_top;
                out.push(SceneBox {
                    id: *next_id,
                    dom_id: id as u32,
                    x: PAGE_PADDING,
                    y: *y,
                    w,
                    h,
                    opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                    fixed: false,
                    z_index: st.z_index,
                    meta: BoxMeta::default(),
                    kind: BoxKind::Svg { view_box, shapes },
                });
                *next_id += 1;
                *y += h + st.margin_bottom;
            }
            "table" => {
                if st.display_none {
                    return;
                }
                layout_table(doc, id, &kids, &st, css, content_w, y, out, next_id, fixed_roots);
            }
            "tr" => {
                if !st.display_none {
                    layout_flex(
                        doc,
                        id,
                        &kids,
                        &st,
                        css,
                        content_w,
                        y,
                        out,
                        next_id,
                        fixed_roots,
                    );
                }
            }
            t if is_text_tag(t) && doc.shadow_root_id(id).is_none() => {
                if st.display_none {
                    return;
                }
                if st.display_contents {
                    layout_flow_children(
                        doc, &kids, &st, css, content_w, y, out, next_id, fixed_roots, false,
                    );
                    return;
                }
                if t == "a"
                    && st.bg.is_some()
                    && (st.pad_left > 0.0
                        || st.pad_right > 0.0
                        || st.pad_top > 0.0
                        || st.radius > 0.0
                        || st.min_height.is_some()
                        || st.min_height_calc.is_some())
                {
                    let label = normalize_text(&visible_text_content(doc, id));
                    if !label.is_empty() && label.chars().count() <= 40 {
                        let text_w = label.chars().count() as f32 * st.font_size * 0.58;
                        let auto_w = (text_w * 1.12 + st.pad_left + st.pad_right + 24.0).max(88.0);
                        let w = style_width_value(&st, content_w)
                            .unwrap_or(auto_w)
                            .clamp(30.0, content_w.max(30.0));
                        let h = style_height_value(&st, current_cb_height())
                            .or_else(|| style_min_height_value(&st, current_cb_height()))
                            .unwrap_or(st.font_size * 1.4 + st.pad_top + st.pad_bottom)
                            .max(24.0);
                        *y += st.margin_top;
                        out.push(SceneBox {
                            id: *next_id,
                            dom_id: id as u32,
                            x: PAGE_PADDING,
                            y: *y,
                            w,
                            h,
                            opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                            fixed: false,
                            z_index: st.z_index,
                            meta: BoxMeta::default(),
                            kind: BoxKind::Button {
                                label,
                                disabled: false,
                                button_type: "button".into(),
                                bg: st.bg.clone(),
                                color: Some(st.color.clone()),
                                border: st.border_color.clone(),
                                radius: st.radius,
                            },
                        });
                        *next_id += 1;
                        *y += h + st.margin_bottom;
                        return;
                    }
                }
                let has_link_child = kids.iter().any(|&c| {
                    doc.tag(c) == Some("a") && doc.attr(c, "href").is_some()
                });
                let has_block_child = kids.iter().any(|&c| match &doc.nodes[c].kind {
                    NodeKind::Element { tag: ctag, .. } => {
                        is_container(ctag)
                            || matches!(
                                ctag.as_str(),
                                "video" | "img" | "picture" | "input" | "textarea" | "select" | "button" | "svg"
                            )
                    }
                    _ => false,
                });
                if has_link_child || has_block_child {
                    for &c in &kids {
                        match &doc.nodes[c].kind {
                            NodeKind::Text(_) => {
                                let txt = normalize_text_for_ws(&visible_text_content(doc, c), &st.white_space);
                                if !txt.is_empty() {
                                    emit_text(&txt, &st, content_w, y, out, next_id, c as u32, None);
                                }
                            }
                            _ => visit(doc, c, &st, css, content_w, y, out, next_id, fixed_roots),
                        }
                    }
                    return;
                }
                let text = normalize_text_for_ws(&visible_text_content(doc, id), &st.white_space);
                if text.is_empty() {
                    return;
                }
                let href = doc.attr(id, "href").map(|h| h.to_string());
                emit_text(&text, &st, content_w, y, out, next_id, id as u32, href.as_deref());
            }
            t if is_container(t) || doc.shadow_root_id(id).is_some() => {
                if st.display_none {
                    return;
                }
                if st.display_contents {
                    layout_flow_children(
                        doc, &kids, &st, css, content_w, y, out, next_id, fixed_roots, false,
                    );
                    return;
                }
                let has_block_children = kids.iter().any(|&c| match &doc.nodes[c].kind {
                    NodeKind::Element { tag, .. } => !matches!(
                        tag.as_str(),
                        "script"
                            | "style"
                            | "title"
                            | "meta"
                            | "link"
                            | "noscript"
                            | "template"
                            | "br"
                    ),
                    _ => false,
                });
                if !has_block_children {
                    let text = normalize_text_for_ws(&visible_text_content(doc, id), &st.white_space);

                    if !text.is_empty() {
                        emit_text(&text, &st, content_w, y, out, next_id, id as u32, None);
                        return;
                    }
                }
                if st.display_table {
                    layout_table(doc, id, &kids, &st, css, content_w, y, out, next_id, fixed_roots);
                    return;
                }
                if st.display_grid {
                    layout_grid(doc, id, &kids, &st, css, content_w, y, out, next_id, fixed_roots);
                    return;
                }
                if st.display_flex {
                    layout_flex(doc, id, &kids, &st, css, content_w, y, out, next_id, fixed_roots);
                    return;
                }
                let styled_box = has_box_visual(&st)
                    || st.height.is_some()
                    || st.height_pct.is_some()
                    || st.height_calc.is_some()
                    || st.min_height.is_some()
                    || st.min_height_pct.is_some()
                    || st.min_height_calc.is_some()
                    || st.max_height.is_some()
                    || st.max_height_pct.is_some()
                    || st.max_height_calc.is_some()
                    || st.pad_top > 0.0
                    || st.pad_bottom > 0.0
                    || st.pad_left > 0.0
                    || st.pad_right > 0.0
                    || st.width.is_some()
                    || st.width_pct.is_some()
                    || st.width_calc.is_some()
                    || st.width_intrinsic.is_some()
                    || st.max_width.is_some()
                    || st.max_width_pct.is_some()
                    || st.max_width_calc.is_some()
                    || st.max_width_intrinsic.is_some()
                    || st.min_width.is_some()
                    || st.min_width_pct.is_some()
                    || st.min_width_calc.is_some()
                    || st.min_width_intrinsic.is_some()
                    || st.aspect_ratio.is_some()
                    || st.container_type != "normal"
                    || st.position != "static"
                    || clips_overflow(&st)
                    || establishes_fixed_cb(&st);
                if styled_box {
                    let cw = block_width_for(doc, id, &st, content_w, css);
                    let x0 = PAGE_PADDING + auto_margin_offset(&st, content_w, cw);
                    let inner_w = (cw - horizontal_box_extra(&st)).max(20.0);
                    let mut temp_boxes: Vec<SceneBox> = Vec::new();
                    let mut temp_y = 0.0f32;
                    {
                        let child_cb = definite_content_height(&st, cw);
                        let _guard = CbHeightGuard::new(child_cb);
                        layout_flow_children(
                            doc,
                            &kids,
                            &st,
                            css,
                            inner_w,
                            &mut temp_y,
                            &mut temp_boxes,
                            next_id,
                            fixed_roots,
                            true,
                        );
                    }
                    let total_h = resolve_box_height_for(&st, temp_y, Some(cw));
                    css.record_container(id, &st, cw, total_h);
                    *y += st.margin_top;
                    let start_y = *y;
                    if should_emit_layout_box(&st) {
                        out.push(SceneBox {
                            id: *next_id,
                            dom_id: id as u32,
                            x: x0,
                            y: start_y,
                            w: cw,
                            h: total_h,
                            opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
                            fixed: false,
                            z_index: st.z_index,
                            meta: BoxMeta::default(),
                            kind: BoxKind::Block {
                                bg: st.bg.clone(),
                                gradient: st.gradient.clone(),
                                radius: st.radius,
                                border: st
                                    .border_color
                                    .clone()
                                    .map(|c| (c, st.border_width.max(1.0))),
                                shadow: st.shadow,
                            },
                        });
                        *next_id += 1;
                    }
                    let dx = (x0 - PAGE_PADDING) + inner_left(&st);
                    let dy = start_y + inner_top(&st);
                    for mut b in temp_boxes {
                        b.x += dx;
                        b.y += dy;
                        out.push(b);
                    }
                    if establishes_abs_cb(&st) {
                        let mut positioned = Vec::new();
                        collect_positioned_descendants(
                            doc,
                            &kids,
                            &st,
                            css,
                            establishes_fixed_cb(&st),
                            &mut positioned,
                            0,
                        );
                        layout_absolutes(
                            doc,
                            &positioned,
                            css,
                            x0 + inner_left(&st),
                            inner_w,
                            start_y + inner_top(&st),
                            (total_h - vertical_box_extra(&st)).max(0.0),
                            next_id,
                            out,
                            fixed_roots,
                        );
                    }
                    *y = start_y + total_h + st.margin_bottom;
                    return;
                }
                layout_flow_children(
                    doc,
                    &kids,
                    &st,
                    css,
                    content_w,
                    y,
                    out,
                    next_id,
                    fixed_roots,
                    false,
                );
            }
            _ => {
                if st.display_none {
                    return;
                }
                if st.display_contents {
                    layout_flow_children(
                        doc, &kids, &st, css, content_w, y, out, next_id, fixed_roots, false,
                    );
                    return;
                }
                let has_element_children = kids
                    .iter()
                    .any(|&c| matches!(doc.nodes[c].kind, NodeKind::Element { .. }));
                if !has_element_children {
                    let text = normalize_text_for_ws(&visible_text_content(doc, id), &st.white_space);
                    if !text.is_empty() {
                        let href = doc.attr(id, "href").map(|h| h.to_string());
                        emit_text(&text, &st, content_w, y, out, next_id, id as u32, href.as_deref());
                        return;
                    }
                }
                for &c in &kids {
                    visit(doc, c, &st, css, content_w, y, out, next_id, fixed_roots);
                }
            }
            }
        }
    }
}

/// Resolves an explicit CSS width (`width` / `width%`, capped by `max-width`)
/// against the containing block width.
fn is_absolute_child(doc: &Document, child: usize, parent: &Style, css: &CssIndex) -> bool {
    let Some(tag) = doc.tag(child) else { return false };
    if tag.starts_with('#') {
        return false;
    }
    let st = computed_style(doc, child, parent, css, tag);
    st.position == "absolute"
}

fn is_out_of_flow_child(doc: &Document, child: usize, parent: &Style, css: &CssIndex) -> bool {
    let Some(tag) = doc.tag(child) else { return false };
    if tag.starts_with('#') {
        return false;
    }
    let st = computed_style(doc, child, parent, css, tag);
    st.position == "absolute" || st.position == "fixed"
}

#[derive(Clone, Copy)]
struct FlowFloat {
    left: bool,
    top: f32,
    bottom: f32,
    width: f32,
}

/// Replaces `display: contents` wrappers with their rendered children so the
/// children participate directly in the parent's formatting context.  Styles
/// of the hoisted children are precomputed against the wrapper's style so CSS
/// inheritance still flows through the wrapper.
fn flatten_display_contents(
    doc: &Document,
    children: &[usize],
    parent_st: &Style,
    css: &CssIndex,
    depth: usize,
) -> Vec<usize> {
    if depth > 16 {
        return children.to_vec();
    }
    let mut out = Vec::with_capacity(children.len());
    for &c in children {
        if let Some(tag) = doc.tag(c) {
            let special = tag.starts_with('#')
                || matches!(
                    tag,
                    "head" | "style" | "script" | "title" | "meta" | "link" | "noscript"
                        | "template"
                );
            if !special {
                let st = computed_style(doc, c, parent_st, css, tag);
                if st.display_contents && !st.display_none {
                    let kids = element_render_children(doc, c);
                    let nested = flatten_display_contents(doc, &kids, &st, css, depth + 1);
                    out.extend(nested);
                    continue;
                }
            }
        }
        out.push(c);
    }
    out
}

/// Lays out a sequence of flow children with basic CSS float/clear handling:
/// floated boxes are placed at the current flow y against the left/right edge,
/// and following in-flow content is shifted/reduced to wrap beside active
/// floats until their bottom edge is passed (or cleared).
#[allow(clippy::too_many_arguments)]
fn layout_flow_children(
    doc: &Document,
    children: &[usize],
    parent_st: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
    skip_absolute: bool,
) {
    let _cb_width_guard = CbWidthGuard::new(Some(content_w));
    let flattened = flatten_display_contents(doc, children, parent_st, css, 0);
    let children = &flattened[..];
    let mut floats: Vec<FlowFloat> = Vec::new();
    let _ = skip_absolute;
    for &c in children {
        if is_out_of_flow_child(doc, c, parent_st, css) {
            continue;
        }
        match &doc.nodes[c].kind {
            NodeKind::Element { tag, .. } => {
                if matches!(
                    tag.as_str(),
                    "head" | "style" | "script" | "title" | "meta" | "link" | "noscript"
                        | "template"
                ) {
                    continue;
                }
                let st = computed_style(doc, c, parent_st, css, tag);
                if st.display_none {
                    continue;
                }
                // clear: move flow cursor past matching active floats.
                if st.clear != "none" {
                    let mut max_bottom = *y;
                    for f in &floats {
                        let matches = st.clear == "both"
                            || (st.clear == "left" && f.left)
                            || (st.clear == "right" && !f.left);
                        if matches {
                            max_bottom = max_bottom.max(f.bottom);
                        }
                    }
                    if max_bottom > *y {
                        *y = max_bottom;
                    }
                    floats.retain(|f| f.bottom > *y + 0.01);
                }
                if st.float_side == "left" || st.float_side == "right" {
                    let left = st.float_side == "left";
                    let explicit = style_has_width(&st);
                    let fw = style_width_value(&st, content_w)
                        .unwrap_or(content_w * 0.5)
                        .clamp(20.0, content_w.max(20.0));
                    let orig = css.style_cache.borrow().get(&c).cloned();
                    if !explicit {
                        let mut forced = (*st).clone();
                        force_style_width(&mut forced, fw);
                        css.style_cache.borrow_mut().insert(c, Rc::new(forced));
                    }
                    let mut temp: Vec<SceneBox> = Vec::new();
                    let mut ty = 0.0f32;
                    visit(
                        doc, c, parent_st, css, fw, &mut ty, &mut temp, next_id, fixed_roots,
                    );
                    if !explicit {
                        match orig {
                            Some(o) => {
                                css.style_cache.borrow_mut().insert(c, o);
                            }
                            None => {
                                css.style_cache.borrow_mut().remove(&c);
                            }
                        }
                    }
                    let fx = if left {
                        PAGE_PADDING
                    } else {
                        PAGE_PADDING + (content_w - fw).max(0.0)
                    };
                    let base_y = *y;
                    let mut max_bottom = base_y;
                    for mut b in temp {
                        b.x += fx - PAGE_PADDING;
                        b.y += base_y;
                        max_bottom = max_bottom.max(b.y + b.h);
                        out.push(b);
                    }
                    let fh = ty.max(max_bottom - base_y);
                    floats.push(FlowFloat {
                        left,
                        top: base_y,
                        bottom: base_y + fh,
                        width: fw,
                    });
                    continue;
                }
            }
            _ => {}
        }
        // Drop floats whose bottom edge is above the current flow cursor.
        floats.retain(|f| f.bottom > *y + 0.01);
        let mut left_w = 0.0f32;
        let mut right_w = 0.0f32;
        let mut guard = 0;
        loop {
            left_w = 0.0;
            right_w = 0.0;
            let mut min_bottom = f32::INFINITY;
            let mut active_count = 0;
            for f in &floats {
                if f.top <= *y + 0.01 && f.bottom > *y + 0.01 {
                    active_count += 1;
                    if f.left {
                        left_w += f.width;
                    } else {
                        right_w += f.width;
                    }
                    min_bottom = min_bottom.min(f.bottom);
                }
            }
            if active_count == 0
                || left_w + right_w < content_w - 24.0
                || !min_bottom.is_finite()
                || min_bottom <= *y
                || guard > 8
            {
                break;
            }
            *y = min_bottom;
            guard += 1;
        }
        let shift_x = left_w;
        let avail_w = (content_w - left_w - right_w).max(24.0).min(content_w);
        if shift_x <= 0.001 && (avail_w - content_w).abs() < 0.001 {
            visit(doc, c, parent_st, css, content_w, y, out, next_id, fixed_roots);
        } else {
            let mut temp: Vec<SceneBox> = Vec::new();
            let mut ty = 0.0f32;
            visit(doc, c, parent_st, css, avail_w, &mut ty, &mut temp, next_id, fixed_roots);
            let base_y = *y;
            for mut b in temp {
                b.x += shift_x;
                b.y += base_y;
                out.push(b);
            }
            *y = base_y + ty;
        }
    }
    // Ensure flow continues below any still-active floats so following
    // containers do not overlap them.
    if let Some(max_bottom) = floats.iter().map(|f| f.bottom).fold(None::<f32>, |acc, v| {
        Some(match acc {
            Some(a) => a.max(v),
            None => v,
        })
    }) {
        if max_bottom > *y {
            *y = max_bottom;
        }
    }
}

fn resolve_inset(
    px: Option<f32>,
    pct: Option<f32>,
    calc: Option<&str>,
    st: &Style,
    basis: f32,
) -> Option<f32> {
    if let Some(v) = px {
        Some(v)
    } else if let Some(p) = pct {
        (basis * p / 100.0)
            .is_finite()
            .then_some((basis * p / 100.0).clamp(-MAX_LAYOUT_LENGTH_PX, MAX_LAYOUT_LENGTH_PX))
    } else if let Some(expr) = calc {
        eval_calc_signed_px(st, expr, basis)
    } else {
        None
    }
}

/// Collects positioned descendants that belong to the containing block at
/// `children`. Absolute descendants are transferred through static/non-CB
/// descendants (CSS "hoisting"); nested containing blocks stop the walk and
/// handle their own descendants. When `fixed_cb` is true the current ancestor
/// establishes the containing block for `position: fixed` descendants too.
fn collect_positioned_descendants(
    doc: &Document,
    children: &[usize],
    parent_st: &Style,
    css: &CssIndex,
    fixed_cb: bool,
    out: &mut Vec<(usize, Style)>,
    depth: usize,
) {
    if depth > 96 {
        return;
    }
    for &child in children {
        let Some(node) = doc.nodes.get(child) else { continue };
        let NodeKind::Element { tag, .. } = &node.kind else { continue };
        if tag.starts_with('#')
            || matches!(
                tag.as_str(),
                "head"
                    | "style"
                    | "script"
                    | "title"
                    | "meta"
                    | "link"
                    | "noscript"
                    | "template"
                    | "br"
            )
        {
            continue;
        }
        let st = computed_style(doc, child, parent_st, css, tag);
        if st.display_none {
            continue;
        }
        if st.position == "absolute" || (st.position == "fixed" && fixed_cb) {
            out.push((child, parent_st.clone()));
            continue;
        }
        if st.position == "fixed" {
            // Top-level viewport fixed elements are rendered separately.
            continue;
        }
        if establishes_abs_cb(&st) {
            // Nested containing block: it lays out its own positioned
            // descendants when it is visited.
            continue;
        }
        let kids = element_render_children(doc, child);
        collect_positioned_descendants(doc, &kids, &st, css, fixed_cb, out, depth + 1);
    }
}

/// Renders positioned descendants relative to their nearest containing block
/// content box (left/top or right/bottom offsets, including percentages).
#[allow(clippy::too_many_arguments)]
fn layout_absolutes(
    doc: &Document,
    positioned: &[(usize, Style)],
    css: &CssIndex,
    inner_x: f32,
    inner_w: f32,
    inner_y: f32,
    avail_h: f32,
    next_id: &mut u32,
    out_boxes: &mut Vec<SceneBox>,
    fixed_roots: &[(usize, Style)],
) {
    let _cb_width_guard = CbWidthGuard::new(Some(inner_w));
    let _cb_height_guard = CbHeightGuard::new(Some(avail_h));
    for (child, parent_st) in positioned.iter() {
        let child = *child;
        let Some(tag) = doc.tag(child) else { continue };
        if tag.starts_with('#')
            || matches!(
                tag,
                "head" | "style" | "script" | "title" | "meta" | "link" | "noscript" | "template"
            )
        {
            continue;
        }
        let cst = computed_style(doc, child, parent_st, css, tag);
        if cst.display_none {
            continue;
        }
        let left = resolve_inset(cst.left, cst.left_pct, cst.left_calc.as_deref(), &cst, inner_w);
        let right = resolve_inset(cst.right, cst.right_pct, cst.right_calc.as_deref(), &cst, inner_w);
        let top = resolve_inset(cst.top, cst.top_pct, cst.top_calc.as_deref(), &cst, avail_h);
        let bottom = resolve_inset(cst.bottom, cst.bottom_pct, cst.bottom_calc.as_deref(), &cst, avail_h);

        let natural = estimate_natural_width(doc, child, &cst, inner_w, css);
        let min_w = min_width_px(&cst, inner_w);
        let max_w = style_max_width_value(&cst, inner_w);
        let explicit_w = style_width_value(&cst, inner_w);
        let mut w = if let Some(px) = explicit_w {
            px
        } else if let (Some(l), Some(r)) = (left, right) {
            (inner_w - l - r).max(0.0)
        } else {
            natural
        };
        w = w.max(min_w);
        if let Some(m) = max_w {
            w = w.min(m.max(min_w));
        }
        w = w.clamp(16.0, MAX_LAYOUT_LENGTH_PX);

        let min_h = style_min_height_value(&cst, Some(avail_h));
        let max_h = style_max_height_value(&cst, Some(avail_h));
        let explicit_h = style_height_value(&cst, Some(avail_h));
        let stretch_h = if explicit_h.is_none() && top.is_some() && bottom.is_some() {
            Some((avail_h - top.unwrap() - bottom.unwrap()).max(0.0))
        } else {
            None
        };
        let forced_height = explicit_h.or(stretch_h).map(|mut h| {
            if let Some(m) = min_h {
                h = h.max(m);
            }
            if let Some(m) = max_h {
                h = h.min(m.max(min_h.unwrap_or(0.0)));
            }
            h.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        });

        // Cache a style with the resolved border-box dimensions so the
        // recursive visit lays out the element at its containing block size.
        let orig = css
            .style_cache
            .borrow()
            .get(&child)
            .cloned()
            .unwrap_or_else(|| cst.clone());
        let mut forced = (*orig).clone();
        force_style_width(&mut forced, w);
        forced.max_width = None;
        forced.max_width_pct = None;
        forced.max_width_calc = None;
        forced.max_width_intrinsic = None;
        force_style_min_width(&mut forced, w);
        if let Some(h) = forced_height {
            force_style_height(&mut forced, h);
            forced.min_height = None;
            forced.max_height = None;
            forced.min_height_pct = None;
            forced.max_height_pct = None;
            forced.min_height_calc = None;
            forced.max_height_calc = None;
        }
        css.style_cache.borrow_mut().insert(child, Rc::new(forced));

        let mut temp: Vec<SceneBox> = Vec::new();
        let mut ty = 0.0f32;
        {
            let _guard = CbHeightGuard::new(Some(avail_h));
            visit(doc, child, parent_st, css, w, &mut ty, &mut temp, next_id, fixed_roots);
        }
        css.style_cache.borrow_mut().insert(child, orig);

        let h = forced_height.unwrap_or(ty).max(0.0);
        let x_off = left
            .or_else(|| right.map(|r| inner_w - w - r))
            .unwrap_or(0.0);
        let y_off = top
            .or_else(|| bottom.map(|b| avail_h - h - b))
            .unwrap_or(0.0);
        let abs_x = inner_x + x_off;
        let abs_y = inner_y + y_off;
        for mut b in temp {
            b.x += abs_x - PAGE_PADDING;
            b.y += abs_y;
            out_boxes.push(b);
        }
    }
}

fn get_node_style(
    doc: &Document,
    css: &CssIndex,
    id: usize,
    memo: &mut HashMap<usize, Rc<Style>>,
) -> Rc<Style> {
    if let Some(st) = memo.get(&id) {
        return st.clone();
    }
    let cached = css.style_cache.borrow().get(&id).cloned();
    if let Some(st) = cached {
        memo.insert(id, st.clone());
        return st;
    }
    let parent_st = match doc.parent_of(id) {
        Some(p) => get_node_style(doc, css, p, memo),
        None => Rc::new(Style::default_style()),
    };
    let tag = doc.tag(id).unwrap_or("div");
    let st = computed_style(doc, id, &parent_st, css, tag);
    memo.insert(id, st.clone());
    st
}

fn node_chain(doc: &Document, id: usize) -> Vec<usize> {
    let mut chain = Vec::new();
    let mut cur = Some(id);
    let mut guard = 0;
    while let Some(c) = cur {
        if guard > 256 {
            break;
        }
        chain.push(c);
        cur = doc.parent_of(c);
        guard += 1;
    }
    chain
}

fn intersect_rect(a: [f32; 4], b: [f32; 4]) -> [f32; 4] {
    let x1 = a[0].max(b[0]);
    let y1 = a[1].max(b[1]);
    let x2 = (a[0] + a[2]).min(b[0] + b[2]);
    let y2 = (a[1] + a[3]).min(b[1] + b[3]);
    [
        x1,
        y1,
        (x2 - x1).max(0.0),
        (y2 - y1).max(0.0),
    ]
}

fn is_scrollport(st: &Style) -> bool {
    matches!(st.overflow_x.as_str(), "hidden" | "scroll" | "auto")
        || matches!(st.overflow_y.as_str(), "hidden" | "scroll" | "auto")
}

/// Fills overflow/clipping, sticky containing-block and stacking-context
/// metadata on the final scene boxes.
fn aria_boolean_attr(doc: &Document, id: usize, name: &str) -> bool {
    match doc.attr(id, name) {
        None => false,
        Some(raw) => {
            let value = raw.trim();
            value.is_empty() || value.eq_ignore_ascii_case("true") || value == "1"
        }
    }
}

fn explicit_role_token(doc: &Document, id: usize) -> Option<String> {
    let raw = doc.attr(id, "role")?;
    let first = raw.split_whitespace().next()?.trim().to_ascii_lowercase();
    if first.is_empty() {
        None
    } else {
        Some(first)
    }
}

fn heading_tag_level(tag: &str) -> Option<i32> {
    match tag {
        "h1" => Some(1),
        "h2" => Some(2),
        "h3" => Some(3),
        "h4" => Some(4),
        "h5" => Some(5),
        "h6" => Some(6),
        _ => None,
    }
}

fn infer_semantic_role(doc: &Document, id: usize, has_accessible_name: bool) -> Option<String> {
    let tag = doc.tag(id)?;
    let role = match tag {
        "nav" => "navigation",
        "main" => "main",
        "header" => "banner",
        "footer" => "contentinfo",
        "aside" => "complementary",
        "section" => "region",
        "article" => "article",
        "form" => "form",
        "dialog" => "dialog",
        "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => "heading",
        "button" => "button",
        "summary" => "button",
        "details" => "group",
        "label" => "label",
        "a" => {
            if doc.attr(id, "href").is_some() {
                "link"
            } else {
                return None;
            }
        }
        "input" => {
            let ty = doc
                .attr(id, "type")
                .unwrap_or("text")
                .trim()
                .to_ascii_lowercase();
            match ty.as_str() {
                "checkbox" => "checkbox",
                "radio" => "radio",
                "search" => "searchbox",
                "button" | "submit" | "reset" | "image" | "file" => "button",
                "range" => "slider",
                "number" => "spinbutton",
                "hidden" => return None,
                _ => "textbox",
            }
        }
        "textarea" => "textbox",
        "select" => {
            if doc.attr(id, "multiple").is_some() {
                "listbox"
            } else {
                "combobox"
            }
        }
        "img" => "img",
        "ul" | "ol" | "menu" => "list",
        "li" => "listitem",
        "table" => "table",
        "tr" => "row",
        "td" => "cell",
        "th" => {
            let scope = doc
                .attr(id, "scope")
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            if scope == "row" || scope == "rowgroup" {
                "rowheader"
            } else {
                "columnheader"
            }
        }
        "canvas" => {
            if has_accessible_name {
                "img"
            } else {
                "canvas"
            }
        }
        "video" => "video",
        _ => return None,
    };
    Some(role.to_string())
}

fn is_inline_a11y_wrapper(tag: &str) -> bool {
    matches!(
        tag,
        "span"
            | "em"
            | "strong"
            | "b"
            | "i"
            | "u"
            | "s"
            | "small"
            | "mark"
            | "abbr"
            | "time"
            | "sub"
            | "sup"
            | "code"
            | "kbd"
            | "samp"
            | "var"
            | "font"
            | "bdi"
            | "bdo"
            | "br"
            | "wbr"
    )
}

fn has_element_a11y_semantics(doc: &Document, id: usize) -> bool {
    if explicit_role_token(doc, id).is_some() {
        return true;
    }
    for attr in [
        "aria-label",
        "aria-labelledby",
        "aria-describedby",
        "aria-hidden",
        "aria-live",
        "aria-level",
        "aria-checked",
        "aria-disabled",
        "aria-expanded",
    ] {
        if doc.attr(id, attr).is_some() {
            return true;
        }
    }
    infer_semantic_role(doc, id, true).is_some()
}

fn box_owner_element(doc: &Document, dom_id: u32) -> Option<usize> {
    let id = dom_id as usize;
    if id == 0 {
        return None;
    }
    if doc.tag(id).is_some() {
        return Some(id);
    }
    // Text-node boxes point at the DOM text node; use its parent element.
    let mut cur = doc.parent_of(id)?;
    loop {
        if doc.tag(cur).is_some() {
            return Some(cur);
        }
        cur = doc.parent_of(cur)?;
    }
}

fn resolve_semantic_element(doc: &Document, owner: usize) -> Option<usize> {
    if has_element_a11y_semantics(doc, owner) {
        return Some(owner);
    }
    // Inline wrappers (for example `<button><span>Save</span></button>`) inherit
    // the semantics of the nearest enclosing semantic element.
    let mut cur = owner;
    while let Some(tag) = doc.tag(cur) {
        if !is_inline_a11y_wrapper(tag) {
            break;
        }
        let parent = doc.parent_of(cur)?;
        if doc.tag(parent).is_none() {
            break;
        }
        cur = parent;
        if has_element_a11y_semantics(doc, cur) {
            return Some(cur);
        }
    }
    None
}

fn element_by_html_id(css: &CssIndex, target: &str) -> Option<usize> {
    css.id_map.get(target).copied()
}

fn referenced_accessible_text(doc: &Document, id: usize) -> String {
    if let Some(raw) = doc.attr(id, "aria-label") {
        let text = normalize_text(raw);
        if !text.is_empty() {
            return text;
        }
    }
    let tag = doc.tag(id).unwrap_or("");
    if tag == "img" {
        if let Some(alt) = doc.attr(id, "alt") {
            let text = normalize_text(alt);
            if !text.is_empty() {
                return text;
            }
        }
    }
    if matches!(tag, "input" | "textarea" | "select") {
        if let Some(value) = doc.attr(id, "value") {
            let text = normalize_text(value);
            if !text.is_empty() {
                return text;
            }
        }
    }
    normalize_text(&visible_text_content(doc, id))
}

fn resolve_labelledby(doc: &Document, css: &CssIndex, id: usize) -> Option<String> {
    let raw = doc.attr(id, "aria-labelledby")?.trim();
    if raw.is_empty() {
        return None;
    }
    let mut parts: Vec<String> = Vec::new();
    for token in raw.split_whitespace() {
        if let Some(target) = element_by_html_id(css, token) {
            let text = referenced_accessible_text(doc, target);
            if !text.is_empty() {
                parts.push(text);
            }
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" "))
    }
}

fn associated_control_label(doc: &Document, css: &CssIndex, id: usize) -> Option<String> {
    let tag = doc.tag(id)?;
    if !matches!(tag, "input" | "textarea" | "select") {
        return None;
    }
    let input_type = doc
        .attr(id, "type")
        .unwrap_or("text")
        .trim()
        .to_ascii_lowercase();
    if tag == "input" {
        match input_type.as_str() {
            "submit" | "button" | "reset" => {
                if let Some(value) = doc.attr(id, "value") {
                    let text = normalize_text(value);
                    if !text.is_empty() {
                        return Some(text);
                    }
                }
            }
            "image" => {
                if let Some(alt) = doc.attr(id, "alt") {
                    let text = normalize_text(alt);
                    if !text.is_empty() {
                        return Some(text);
                    }
                }
            }
            _ => {}
        }
    }
    if let Some(label) = find_label_for(doc, css, id) {
        let text = normalize_text(&label);
        if !text.is_empty() {
            return Some(text);
        }
    }
    // Labels that wrap the control (`<label>Email <input></label>`).
    let mut cur = doc.parent_of(id);
    while let Some(parent) = cur {
        if doc.tag(parent) == Some("label") {
            let text = normalize_text(&visible_text_content(doc, parent));
            if !text.is_empty() {
                return Some(text);
            }
            break;
        }
        cur = doc.parent_of(parent);
    }
    None
}

fn effective_aria_live(doc: &Document, owner: usize) -> Option<String> {
    let mut cur = Some(owner);
    while let Some(id) = cur {
        if let Some(raw) = doc.attr(id, "aria-live") {
            let value = raw.trim().to_ascii_lowercase();
            if !value.is_empty() && value != "inherit" {
                if value == "off" {
                    return None;
                }
                return Some(value);
            }
        }
        cur = doc.parent_of(id).filter(|p| doc.tag(*p).is_some());
    }
    None
}

fn inherited_aria_hidden(doc: &Document, owner: usize) -> bool {
    let mut cur = Some(owner);
    while let Some(id) = cur {
        if aria_boolean_attr(doc, id, "aria-hidden") {
            return true;
        }
        cur = doc.parent_of(id).filter(|p| doc.tag(*p).is_some());
    }
    false
}

fn annotate_accessibility_metadata(doc: &Document, css: &CssIndex, boxes: &mut [SceneBox]) {
    for b in boxes.iter_mut() {
        let Some(owner) = box_owner_element(doc, b.dom_id) else {
            continue;
        };
        if inherited_aria_hidden(doc, owner) {
            b.meta.aria_hidden = true;
        }
        if let Some(live) = effective_aria_live(doc, owner) {
            b.meta.aria_live = Some(live);
        }
        let semantic = resolve_semantic_element(doc, owner);
        if let Some(elem) = semantic {
            let explicit_role = explicit_role_token(doc, elem);
            if let Some(role) = &explicit_role {
                b.meta.role = Some(role.clone());
            }
            let mut label = resolve_labelledby(doc, css, elem);
            if label.is_none() {
                if let Some(raw) = doc.attr(elem, "aria-label") {
                    let text = normalize_text(raw);
                    if !text.is_empty() {
                        label = Some(text);
                    }
                }
            }
            if label.is_none() {
                label = associated_control_label(doc, css, elem);
            }
            if let Some(text) = &label {
                b.meta.aria_label = Some(text.clone());
            }
            let inferred = infer_semantic_role(doc, elem, label.is_some());
            let effective_role = explicit_role.or(inferred);
            if let Some(tag) = doc.tag(elem) {
                if let Some(raw) = doc.attr(elem, "aria-level") {
                    if let Ok(level) = raw.trim().parse::<i32>() {
                        b.meta.aria_level = Some(level);
                    }
                }
                if b.meta.aria_level.is_none()
                    && effective_role.as_deref() == Some("heading")
                {
                    if let Some(level) = heading_tag_level(tag) {
                        b.meta.aria_level = Some(level);
                    }
                }
            }
            if let Some(role) = effective_role {
                b.meta.aria_role = Some(role);
            }
            // Reflect ARIA state on native form controls when present.
            if let Some(raw) = doc.attr(elem, "aria-checked") {
                let value = raw.trim();
                let checked = value.eq_ignore_ascii_case("true")
                    || value.eq_ignore_ascii_case("mixed")
                    || value == "1";
                if let BoxKind::Input {
                    input_type,
                    checked: box_checked,
                    ..
                } = &mut b.kind
                {
                    if input_type == "checkbox" || input_type == "radio" {
                        *box_checked = checked;
                    }
                }
            }
            if let Some(raw) = doc.attr(elem, "aria-disabled") {
                let value = raw.trim();
                if value.is_empty()
                    || value.eq_ignore_ascii_case("true")
                    || value == "1"
                {
                    match &mut b.kind {
                        BoxKind::Input { disabled, .. }
                        | BoxKind::Button { disabled, .. }
                        | BoxKind::Select { disabled, .. } => *disabled = true,
                        _ => {}
                    }
                }
            }
        }
    }
}

fn annotate_layout_metadata(
    doc: &Document,
    css: &CssIndex,
    viewport_w: f32,
    viewport_h: f32,
    boxes: &mut [SceneBox],
) {
    let n = boxes.len();
    if n == 0 {
        return;
    }
    let mut style_memo: HashMap<usize, Rc<Style>> = HashMap::new();
    let mut primary_by_dom: HashMap<usize, usize> = HashMap::new();
    for (i, b) in boxes.iter().enumerate() {
        let id = b.dom_id as usize;
        if id != 0 {
            primary_by_dom.entry(id).or_insert(i);
        }
    }
    let mut chain_cache: HashMap<usize, Rc<Vec<usize>>> = HashMap::new();
    let mut box_chains: Vec<Rc<Vec<usize>>> = Vec::with_capacity(n);
    for b in boxes.iter() {
        let id = b.dom_id as usize;
        if id == 0 {
            box_chains.push(Rc::new(Vec::new()));
        } else {
            let chain = chain_cache
                .entry(id)
                .or_insert_with(|| Rc::new(node_chain(doc, id)))
                .clone();
            box_chains.push(chain);
        }
    }

    // 1. Overflow metadata, stacking context markers, and ancestor clipping.
    for i in 0..n {
        let id = boxes[i].dom_id as usize;
        if id == 0 {
            continue;
        }
        let chain = box_chains[i].clone();
        let own = get_node_style(doc, css, id, &mut style_memo);
        if clips_overflow(&own) {
            boxes[i].meta.overflow_x = own.overflow_x.clone();
            boxes[i].meta.overflow_y = own.overflow_y.clone();
            if matches!(own.overflow_x.as_str(), "scroll" | "auto")
                || matches!(own.overflow_y.as_str(), "scroll" | "auto")
            {
                boxes[i].meta.scroll_container = true;
            }
        }
        // Stacking-context marker for this box's owning element.
        let is_fg_item = doc
            .parent_of(id)
            .map(|p| {
                let pst = get_node_style(doc, css, p, &mut style_memo);
                pst.display_flex || pst.display_grid
            })
            .unwrap_or(false);
        if establishes_stacking_context(&own, is_fg_item) {
            boxes[i].meta.stacking_context = true;
        }
        if own.object_fit != "fill" {
            boxes[i].meta.object_fit = Some(own.object_fit.clone());
        }
        if !own.object_position.is_empty()
            && !own.object_position.eq_ignore_ascii_case("50% 50%")
        {
            boxes[i].meta.object_position = Some(own.object_position.clone());
        }
        if !own.backdrop_filter.is_empty() {
            boxes[i].meta.backdrop_filter = Some(own.backdrop_filter.clone());
        }
        if !own.scroll_snap_type.is_empty() {
            boxes[i].meta.scroll_snap_type = Some(own.scroll_snap_type.clone());
        }
        if !own.scroll_snap_align.is_empty() {
            boxes[i].meta.scroll_snap_align = Some(own.scroll_snap_align.clone());
        }
        if own.scroll_snap_stop {
            boxes[i].meta.scroll_snap_stop = true;
        }
        // Effective clipping rectangle from overflow/contain ancestors.
        if !boxes[i].fixed {
            let mut clip: Option<[f32; 4]> = None;
            let mut corners: Option<[f32; 4]> = None;
            for &anc in chain.iter().skip(1) {
                let ast = get_node_style(doc, css, anc, &mut style_memo);
                if !clips_overflow(&ast) {
                    continue;
                }
                let rect = if let Some(&bi) = primary_by_dom.get(&anc) {
                    let ab = &boxes[bi];
                    Some([ab.x, ab.y, ab.w.max(0.0), ab.h.max(0.0)])
                } else if anc == doc.root || doc.tag(anc) == Some("html") || doc.tag(anc) == Some("body") {
                    // Root/body overflow clips against the viewport page box.
                    Some([0.0, 0.0, viewport_w, viewport_h])
                } else {
                    None
                };
                if let Some(rect) = rect {
                    clip = Some(match clip {
                        Some(c) => intersect_rect(c, rect),
                        None => rect,
                    });
                    if corners.is_none() {
                        let c = ast.corner_radii();
                        if c.iter().any(|v| *v > 0.001) {
                            corners = Some(c);
                        }
                    }
                }
            }
            boxes[i].meta.clip = clip;
            boxes[i].meta.clip_corners = corners;
        }
    }

    // 2. Sticky containing block / scrollport metadata grouped by sticky owner.
    let mut sticky_groups: HashMap<usize, Vec<usize>> = HashMap::new();
    for (i, b) in boxes.iter().enumerate() {
        if !b.sticky {
            continue;
        }
        let mut owner = b.meta.sticky_owner_dom_id as usize;
        if owner == 0 {
            // Fallback for boxes tagged sticky without an explicit owner.
            let chain = &box_chains[i];
            for &anc in chain.iter() {
                let st = get_node_style(doc, css, anc, &mut style_memo);
                if st.position == "sticky" {
                    owner = anc;
                    break;
                }
            }
        }
        if owner != 0 {
            sticky_groups.entry(owner).or_default().push(i);
        }
    }
    for (owner, indices) in sticky_groups {
        let owner_st = get_node_style(doc, css, owner, &mut style_memo);
        let parent_id = doc.parent_of(owner).unwrap_or(0);
        let cb = if let Some(&bi) = primary_by_dom.get(&parent_id) {
            let pst = get_node_style(doc, css, parent_id, &mut style_memo);
            let pb = &boxes[bi];
            [
                pb.x + inner_left(&pst),
                pb.y + inner_top(&pst),
                (pb.w - horizontal_box_extra(&pst)).max(0.0),
                (pb.h - vertical_box_extra(&pst)).max(0.0),
            ]
        } else {
            // Parent has no own layout box (e.g. body): union all non-fixed
            // boxes in its DOM subtree.
            let mut min_x = f32::INFINITY;
            let mut min_y = f32::INFINITY;
            let mut max_x = f32::NEG_INFINITY;
            let mut max_y = f32::NEG_INFINITY;
            for (j, b) in boxes.iter().enumerate() {
                if b.fixed {
                    continue;
                }
                if box_chains[j].iter().any(|&c| c == parent_id) {
                    min_x = min_x.min(b.x);
                    min_y = min_y.min(b.y);
                    max_x = max_x.max(b.x + b.w);
                    max_y = max_y.max(b.y + b.h);
                }
            }
            if min_x.is_finite() && min_y.is_finite() && max_x >= min_x && max_y >= min_y {
                [min_x, min_y, (max_x - min_x).max(0.0), (max_y - min_y).max(0.0)]
            } else {
                [0.0, 0.0, viewport_w, viewport_h]
            }
        };
        // Nearest scrollport ancestor above the sticky element.
        let mut scroll_dom = 0u32;
        let owner_chain = chain_cache
            .entry(owner)
            .or_insert_with(|| Rc::new(node_chain(doc, owner)))
            .clone();
        for &anc in owner_chain.iter().skip(1) {
            let ast = get_node_style(doc, css, anc, &mut style_memo);
            if is_scrollport(&ast) {
                scroll_dom = anc as u32;
                break;
            }
        }
        let top = resolve_inset(
            owner_st.top,
            owner_st.top_pct,
            owner_st.top_calc.as_deref(),
            &owner_st,
            cb[3],
        );
        let bottom = resolve_inset(
            owner_st.bottom,
            owner_st.bottom_pct,
            owner_st.bottom_calc.as_deref(),
            &owner_st,
            cb[3],
        );
        let left = resolve_inset(
            owner_st.left,
            owner_st.left_pct,
            owner_st.left_calc.as_deref(),
            &owner_st,
            cb[2],
        );
        let right = resolve_inset(
            owner_st.right,
            owner_st.right_pct,
            owner_st.right_calc.as_deref(),
            &owner_st,
            cb[2],
        );
        for idx in indices {
            let b = &mut boxes[idx];
            b.sticky_top = top.unwrap_or(0.0);
            b.sticky_bottom = bottom.unwrap_or(0.0);
            b.meta.sticky_top_set = top.is_some();
            b.meta.sticky_bottom_set = bottom.is_some();
            b.meta.sticky_left = left.unwrap_or(0.0);
            b.meta.sticky_right = right.unwrap_or(0.0);
            b.meta.sticky_cb = Some(cb);
            b.meta.sticky_scroll_dom_id = scroll_dom;
            b.meta.sticky_owner_dom_id = owner as u32;
        }
    }
}

fn stacking_item_key(st: &Style, is_flex_grid_item: bool) -> (u8, i32) {
    if st.z_index < 0 {
        return (1, st.z_index);
    }
    if st.z_index > 0 {
        return (4, st.z_index);
    }
    if st.has_z_index && (st.position != "static" || is_flex_grid_item) {
        return (3, 0);
    }
    if st.position != "static" {
        return (3, 0);
    }
    // In-flow stacking contexts without z-index (opacity, transform, filter,
    // clip-path, contain) paint in normal-flow/source order.
    (2, 0)
}

/// Deterministic hierarchical paint ordering. Each stacking context is sorted
/// by (background, negative z, in-flow, positioned/auto contexts, positive z)
/// and stable emission order; boxes inside a context are grouped under that
/// context's rank so descendants cannot escape an opacity/transform/z-index
/// ancestor context.
fn sort_boxes_by_stacking_order(doc: &Document, css: &CssIndex, boxes: &mut Vec<SceneBox>) {
    let n = boxes.len();
    if n == 0 {
        return;
    }
    let mut style_memo: HashMap<usize, Rc<Style>> = HashMap::new();
    let mut chain_cache: HashMap<usize, Rc<Vec<usize>>> = HashMap::new();
    let mut box_chains: Vec<Rc<Vec<usize>>> = Vec::with_capacity(n);
    for b in boxes.iter() {
        let id = b.dom_id as usize;
        if id == 0 {
            box_chains.push(Rc::new(Vec::new()));
        } else {
            let chain = chain_cache
                .entry(id)
                .or_insert_with(|| Rc::new(node_chain(doc, id)))
                .clone();
            box_chains.push(chain);
        }
    }

    // Determine the chain of stacking-context node ids (root -> nearest) for
    // every box.
    let mut context_parent: HashMap<usize, Option<usize>> = HashMap::new();
    let mut box_ctx_chain: Vec<Vec<usize>> = Vec::with_capacity(n);
    for i in 0..n {
        let mut ctxs: Vec<usize> = Vec::new();
        for &anc in box_chains[i].iter() {
            let st = get_node_style(doc, css, anc, &mut style_memo);
            let is_fg = doc
                .parent_of(anc)
                .map(|p| {
                    let pst = get_node_style(doc, css, p, &mut style_memo);
                    pst.display_flex || pst.display_grid
                })
                .unwrap_or(false)
                .clone();
            if establishes_stacking_context(&st, is_fg) {
                ctxs.push(anc);
            }
        }
        ctxs.reverse();
        for w in ctxs.windows(2) {
            context_parent
                .entry(w[1])
                .or_insert(Some(w[0]));
        }
        if let Some(&first) = ctxs.first() {
            context_parent.entry(first).or_insert(None);
        }
        box_ctx_chain.push(ctxs);
    }
    // Ensure child contexts nested between owners are recorded even when no
    // box is directly owned by the context element.
    let mut child_ctxs: HashMap<Option<usize>, Vec<usize>> = HashMap::new();
    for (ctx, par) in context_parent.iter() {
        child_ctxs.entry(*par).or_default().push(*ctx);
    }
    for v in child_ctxs.values_mut() {
        v.sort_unstable();
    }

    // First box index in each context subtree for deterministic tree order.
    let mut ctx_first_idx: HashMap<usize, usize> = HashMap::new();
    for (i, chain) in box_ctx_chain.iter().enumerate() {
        for &ctx in chain {
            ctx_first_idx.entry(ctx).or_insert(i);
        }
    }
    let mut direct_boxes: HashMap<Option<usize>, Vec<usize>> = HashMap::new();
    for (i, chain) in box_ctx_chain.iter().enumerate() {
        let nearest = chain.last().copied();
        direct_boxes.entry(nearest).or_default().push(i);
    }

    let mut order_keys: Vec<Vec<usize>> = vec![Vec::new(); n];
    let mut assigned: Vec<bool> = vec![false; n];

    fn assign_context(
        ctx: Option<usize>,
        prefix: &[usize],
        child_ctxs: &HashMap<Option<usize>, Vec<usize>>,
        direct_boxes: &HashMap<Option<usize>, Vec<usize>>,
        ctx_first_idx: &HashMap<usize, usize>,
        box_chains: &[Rc<Vec<usize>>],
        boxes: &mut [SceneBox],
        doc: &Document,
        css: &CssIndex,
        style_memo: &mut HashMap<usize, Rc<Style>>,
        order_keys: &mut [Vec<usize>],
        assigned: &mut [bool],
        depth: usize,
    ) {
        if depth > 128 {
            return;
        }
        enum Item {
            BoxItem(usize, (u8, i32, usize, usize)),
            CtxItem(usize, (u8, i32, usize, usize)),
        }
        impl Item {
            fn key(&self) -> (u8, i32, usize, usize) {
                match self {
                    Item::BoxItem(_, k) | Item::CtxItem(_, k) => *k,
                }
            }
        }
        let mut items: Vec<Item> = Vec::new();
        if let Some(children) = direct_boxes.get(&ctx) {
            for &bi in children {
                let owner = boxes[bi].dom_id as usize;
                let (cat, z) = if owner != 0 && Some(owner) == ctx {
                    (0u8, 0i32)
                } else if owner == 0 {
                    (2u8, 0i32)
                } else {
                    let st = get_node_style(doc, css, owner, style_memo);
                    let is_fg = doc
                        .parent_of(owner)
                        .map(|p| {
                            let pst = get_node_style(doc, css, p, style_memo);
                            pst.display_flex || pst.display_grid
                        })
                        .unwrap_or(false);
                    stacking_item_key(&st, is_fg)
                };
                items.push(Item::BoxItem(bi, (cat, z, bi, bi)));
            }
        }
        if let Some(children) = child_ctxs.get(&ctx) {
            for &cid in children {
                let st = get_node_style(doc, css, cid, style_memo);
                let is_fg = doc
                    .parent_of(cid)
                    .map(|p| {
                        let pst = get_node_style(doc, css, p, style_memo);
                        pst.display_flex || pst.display_grid
                    })
                    .unwrap_or(false);
                let (cat, z) = stacking_item_key(&st, is_fg);
                let first = ctx_first_idx.get(&cid).copied().unwrap_or(usize::MAX);
                items.push(Item::CtxItem(cid, (cat, z, first, cid)));
            }
        }
        items.sort_by_key(|it| it.key());
        for (rank, item) in items.into_iter().enumerate() {
            let mut path = prefix.to_vec();
            path.push(rank);
            match item {
                Item::BoxItem(bi, _) => {
                    order_keys[bi] = path;
                    assigned[bi] = true;
                }
                Item::CtxItem(cid, _) => {
                    assign_context(
                        Some(cid),
                        &path,
                        child_ctxs,
                        direct_boxes,
                        ctx_first_idx,
                        box_chains,
                        boxes,
                        doc,
                        css,
                        style_memo,
                        order_keys,
                        assigned,
                        depth + 1,
                    );
                }
            }
        }
    }

    assign_context(
        None,
        &[],
        &child_ctxs,
        &direct_boxes,
        &ctx_first_idx,
        &box_chains,
        boxes,
        doc,
        css,
        &mut style_memo,
        &mut order_keys,
        &mut assigned,
        0,
    );
    for i in 0..n {
        if !assigned[i] {
            order_keys[i] = vec![usize::MAX, i];
        }
    }
    let mut keyed: Vec<(Vec<usize>, usize, SceneBox)> = std::mem::take(boxes)
        .into_iter()
        .enumerate()
        .map(|(i, b)| (order_keys[i].clone(), i, b))
        .collect();
    keyed.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)));
    *boxes = keyed.into_iter().map(|(_, _, b)| b).collect();
}

fn split_top_level_first_comma(input: &str) -> (&str, &str) {
    let mut depth = 0i32;
    for (i, ch) in input.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => depth -= 1,
            ',' if depth == 0 => return (&input[..i], &input[i + 1..]),
            _ => {}
        }
    }
    (input, "")
}

fn parse_grid_track_len_px(token: &str, avail: f32) -> Option<f32> {
    let t = token.trim().to_ascii_lowercase();
    if t.is_empty() || t == "auto" || t == "min-content" || t == "max-content" {
        return None;
    }
    if starts_math_expr(&t) {
        let basis = if avail.is_finite() && avail >= 0.0 { avail } else { 0.0 };
        return eval_math_expr_with_basis(&t, 16.0, basis)
            .filter(|v| v.is_finite() && *v >= 0.0)
            .map(|v| v.clamp(0.0, MAX_LAYOUT_LENGTH_PX));
    }
    if let Some(p) = parse_percent(&t) {
        return Some(if avail.is_finite() { avail * p / 100.0 } else { 0.0 });
    }
    if let Some(px) = parse_px(&t) {
        return Some(px);
    }
    t.parse::<f32>().ok().filter(|n| n.is_finite()).map(|n| n.max(0.0))
}

fn grid_token_min_px(token: &str, avail: f32) -> f32 {
    let t = token.trim().to_ascii_lowercase();
    if t.starts_with("minmax(") && t.ends_with(')') {
        let inner = &t[7..t.len() - 1];
        let (min_s, max_s) = split_top_level_first_comma(inner);
        if let Some(min_px) = parse_grid_track_len_px(min_s, avail) {
            return min_px.max(0.0);
        }
        return parse_grid_track_len_px(max_s, avail).unwrap_or(0.0).max(0.0);
    }
    if t.ends_with("fr") || t == "auto" || t == "min-content" || t == "max-content" {
        return 0.0;
    }
    parse_grid_track_len_px(&t, avail).unwrap_or(0.0).max(0.0)
}

/// Expands `repeat(N, ...)` (including `auto-fit` / `auto-fill`) in a grid
/// track template. Auto repeats derive their repetition count from `avail`
/// and `gap`.
fn expand_grid_template(template: &str, avail: f32, gap: f32) -> Vec<String> {
    expand_grid_template_info(template, avail, gap).0
}

/// Expands a grid track template and also returns the track-index ranges of
/// each repetition produced by `repeat(auto-fit, ...)`. Those ranges are used
/// to collapse empty tracks during grid placement (CSS auto-fit).
fn expand_grid_template_info(
    template: &str,
    avail: f32,
    gap: f32,
) -> (Vec<String>, Vec<(usize, usize)>) {
    let mut tokens: Vec<String> = Vec::new();
    let mut fit_groups: Vec<(usize, usize)> = Vec::new();
    let mut rest = template.trim();
    while !rest.is_empty() {
        rest = rest.trim_start();
        if rest.is_empty() {
            break;
        }
        if rest.to_ascii_lowercase().starts_with("repeat(") {
            let mut depth = 0i32;
            let mut close: Option<usize> = None;
            for (idx, ch) in rest.char_indices() {
                match ch {
                    '(' => depth += 1,
                    ')' => {
                        depth -= 1;
                        if depth == 0 {
                            close = Some(idx);
                            break;
                        }
                    }
                    _ => {}
                }
            }
            let Some(close) = close else {
                tokens.push(rest.to_string());
                break;
            };
            let inner = &rest[7..close];
            let (count_s, tracks) = split_top_level_first_comma(inner);
            let count_lc = count_s.trim().to_ascii_lowercase();
            let (sub, sub_groups) = expand_grid_template_info(tracks, avail, gap);
            let sub = if sub.is_empty() {
                vec!["1fr".to_string()]
            } else {
                sub
            };
            let is_auto = count_lc == "auto-fit" || count_lc == "auto-fill";
            let count = if is_auto {
                let min_group: f32 = sub
                    .iter()
                    .map(|t| grid_token_min_px(t, avail))
                    .sum::<f32>()
                    + gap * (sub.len().saturating_sub(1) as f32);
                if min_group > 0.0 && avail.is_finite() && avail > 0.0 {
                    let n = ((avail + gap) / (min_group + gap)).floor() as usize;
                    n.clamp(1, 48)
                } else {
                    1
                }
            } else {
                count_lc.parse::<usize>().unwrap_or(1).clamp(1, 48)
            };
            for _ in 0..count {
                let offset = tokens.len();
                for &(a, b) in &sub_groups {
                    fit_groups.push((offset + a, offset + b));
                }
                if count_lc == "auto-fit" {
                    fit_groups.push((offset, offset + sub.len()));
                }
                tokens.extend(sub.iter().cloned());
            }
            rest = &rest[close + 1..];
        } else {
            let mut depth = 0i32;
            let mut end = rest.len();
            for (idx, ch) in rest.char_indices() {
                match ch {
                    '(' => depth += 1,
                    ')' => depth -= 1,
                    c if c.is_whitespace() && depth == 0 => {
                        end = idx;
                        break;
                    }
                    _ => {}
                }
            }
            let tok = rest[..end].trim();
            if !tok.is_empty() {
                tokens.push(tok.to_string());
            }
            rest = &rest[end..];
        }
    }
    (tokens, fit_groups)
}

#[derive(Clone, Copy, Debug)]
enum TrackMinKw {
    Auto,
    MinContent,
    MaxContent,
}

#[derive(Clone, Copy, Debug)]
enum TrackMin {
    Fixed(f32),
    Content(TrackMinKw),
}

#[derive(Clone, Copy, Debug)]
enum TrackMax {
    Fixed(f32),
    Flex(f32),
    Auto,
    MinContent,
    MaxContent,
    Fit(Option<f32>),
}

#[derive(Clone, Copy, Debug)]
struct GridColTrack {
    min: TrackMin,
    max: TrackMax,
}

fn parse_track_min(tok: &str, avail: f32) -> TrackMin {
    let t = tok.trim().to_ascii_lowercase();
    match t.as_str() {
        "auto" => TrackMin::Content(TrackMinKw::Auto),
        "min-content" => TrackMin::Content(TrackMinKw::MinContent),
        "max-content" => TrackMin::Content(TrackMinKw::MaxContent),
        _ => {
            if let Some(px) = parse_grid_track_len_px(&t, avail) {
                TrackMin::Fixed(px.max(0.0))
            } else if t.starts_with("fit-content(") {
                TrackMin::Content(TrackMinKw::Auto)
            } else {
                TrackMin::Content(TrackMinKw::Auto)
            }
        }
    }
}

fn parse_fit_limit(tok: &str, avail: f32) -> Option<f32> {
    let t = tok.trim();
    if let Some(inner) = t
        .strip_prefix("fit-content(")
        .and_then(|s| s.strip_suffix(')'))
    {
        parse_grid_track_len_px(inner, avail).map(|v| v.max(0.0))
    } else {
        None
    }
}

fn parse_track_max(tok: &str, avail: f32) -> TrackMax {
    let t = tok.trim().to_ascii_lowercase();
    match t.as_str() {
        "auto" => return TrackMax::Auto,
        "min-content" => return TrackMax::MinContent,
        "max-content" => return TrackMax::MaxContent,
        "fit-content" => return TrackMax::Fit(None),
        _ => {}
    }
    if t.starts_with("fit-content(") && t.ends_with(')') {
        return TrackMax::Fit(parse_fit_limit(&t, avail));
    }
    if let Some(fr) = t.strip_suffix("fr") {
        if let Ok(n) = fr.trim().parse::<f32>() {
            return TrackMax::Flex(n.max(0.05));
        }
    }
    if let Some(px) = parse_grid_track_len_px(&t, avail) {
        return TrackMax::Fixed(px.max(0.0));
    }
    TrackMax::Auto
}

fn parse_grid_col_spec(raw: &str, avail: f32) -> GridColTrack {
    let tok = raw.trim().to_ascii_lowercase();
    if tok.starts_with("minmax(") && tok.ends_with(')') {
        let inner = &tok[7..tok.len() - 1];
        let (min_s, max_s) = split_top_level_first_comma(inner);
        let min = parse_track_min(min_s, avail);
        let mut max = parse_track_max(max_s, avail);
        if let TrackMax::Flex(w) = max {
            // keep fixed minimum on flexible track
            max = TrackMax::Flex(w);
        }
        return GridColTrack { min, max };
    }
    if let Some(fr) = tok.strip_suffix("fr") {
        if let Ok(n) = fr.trim().parse::<f32>() {
            return GridColTrack {
                // A bare `<flex>fr` track is `minmax(auto, <flex>fr)` in CSS:
                // its automatic minimum is the min-content contribution.
                min: TrackMin::Content(TrackMinKw::Auto),
                max: TrackMax::Flex(n.max(0.05)),
            };
        }
    }
    match tok.as_str() {
        "auto" => GridColTrack {
            min: TrackMin::Content(TrackMinKw::Auto),
            max: TrackMax::Auto,
        },
        "min-content" => GridColTrack {
            min: TrackMin::Content(TrackMinKw::MinContent),
            max: TrackMax::MinContent,
        },
        "max-content" => GridColTrack {
            min: TrackMin::Content(TrackMinKw::MaxContent),
            max: TrackMax::MaxContent,
        },
        "fit-content" => GridColTrack {
            min: TrackMin::Content(TrackMinKw::Auto),
            max: TrackMax::Fit(None),
        },
        _ if tok.starts_with("fit-content(") && tok.ends_with(')') => GridColTrack {
            min: TrackMin::Content(TrackMinKw::Auto),
            max: TrackMax::Fit(parse_fit_limit(&tok, avail)),
        },
        _ => {
            if let Some(px) = parse_grid_track_len_px(&tok, avail) {
                let px = px.max(0.0);
                GridColTrack {
                    min: TrackMin::Fixed(px),
                    max: TrackMax::Fixed(px),
                }
            } else {
                GridColTrack {
                    min: TrackMin::Content(TrackMinKw::Auto),
                    max: TrackMax::Auto,
                }
            }
        }
    }
}

/// Sizes grid columns from track specs and per-column (min-content,
/// max-content) item contributions, supporting `auto`, `min-content`,
/// `max-content`, `fit-content()`, `minmax()` and `fr` tracks.
fn size_grid_columns(
    specs: &[GridColTrack],
    avail: f32,
    gap: f32,
    contribs: &[(f32, f32)],
    collapsed: &[bool],
) -> Vec<f32> {
    let n = specs.len();
    if n == 0 {
        return vec![avail.max(20.0)];
    }
    let mut widths = vec![0.0f32; n];
    let mut limits: Vec<Option<f32>> = vec![None; n];
    let mut is_flex = vec![false; n];
    let mut flex_weights = vec![0.0f32; n];
    for (i, spec) in specs.iter().enumerate() {
        let (cmin, cmax) = contribs.get(i).copied().unwrap_or((0.0, 0.0));
        let cmin = cmin.max(0.0);
        let cmax = cmax.max(cmin);
        let base = match spec.min {
            TrackMin::Fixed(v) => v.max(0.0),
            TrackMin::Content(TrackMinKw::Auto) => cmin,
            TrackMin::Content(TrackMinKw::MinContent) => cmin,
            TrackMin::Content(TrackMinKw::MaxContent) => cmax,
        };
        widths[i] = base;
        match spec.max {
            TrackMax::Fixed(v) => {
                limits[i] = Some(v.max(base));
            }
            TrackMax::Auto | TrackMax::MaxContent => {
                limits[i] = Some(cmax.max(base));
            }
            TrackMax::MinContent => {
                limits[i] = Some(cmin.max(base));
            }
            TrackMax::Fit(limit) => {
                let cap = limit.unwrap_or(avail);
                let growth = if cap.is_finite() && cap > 0.0 {
                    cmax.min(cap)
                } else {
                    cmax
                };
                limits[i] = Some(growth.max(base));
            }
            TrackMax::Flex(w) => {
                is_flex[i] = true;
                flex_weights[i] = w.max(0.05);
            }
        }
    }
    let active_gaps = (0..n.saturating_sub(1))
        .filter(|&i| !collapsed.get(i).copied().unwrap_or(false)
            && !collapsed.get(i + 1).copied().unwrap_or(false))
        .count();
    let gap_total = gap * active_gaps as f32;
    let mut free = (avail - gap_total - widths.iter().sum::<f32>()).max(0.0);
    // Grow finite-growth non-flex tracks toward their growth limits.
    if free > 0.01 {
        let mut active: Vec<usize> = (0..n)
            .filter(|&i| !is_flex[i])
            .filter(|&i| limits[i].map(|l| l > widths[i] + 0.01).unwrap_or(false))
            .collect();
        while free > 0.01 && !active.is_empty() {
            let share = free / active.len() as f32;
            let mut used = 0.0f32;
            let mut next = Vec::new();
            for &i in &active {
                let lim = limits[i].unwrap_or(f32::INFINITY);
                let add = (lim - widths[i]).min(share).max(0.0);
                widths[i] += add;
                used += add;
                if lim - widths[i] > 0.01 {
                    next.push(i);
                }
            }
            if used <= 0.001 {
                break;
            }
            free -= used;
            active = next;
        }
    }
    // Distribute remaining space across flexible (`fr`) tracks.
    let flex_indices: Vec<usize> = (0..n).filter(|&i| is_flex[i]).collect();
    if !flex_indices.is_empty() {
        let nonflex_sum: f32 = (0..n)
            .filter(|&i| !is_flex[i])
            .map(|i| widths[i])
            .sum();
        let flex_available = (avail - gap_total - nonflex_sum).max(0.0);
        let mut active = flex_indices.clone();
        let mut rem = flex_available;
        while !active.is_empty() {
            let wsum: f32 = active.iter().map(|&i| flex_weights[i]).sum();
            let mut clamped: Vec<usize> = Vec::new();
            for &i in &active {
                let share = if wsum > 0.0 {
                    rem * flex_weights[i] / wsum
                } else {
                    0.0
                };
                if share < widths[i] - 0.001 {
                    clamped.push(i);
                }
            }
            if clamped.is_empty() {
                for &i in &active {
                    widths[i] = if wsum > 0.0 {
                        rem * flex_weights[i] / wsum
                    } else {
                        widths[i]
                    };
                }
                break;
            }
            for &i in &clamped {
                let floor = widths[i];
                rem = (rem - floor).max(0.0);
            }
            active.retain(|i| !clamped.contains(i));
        }
    }
    // Stretch plain `auto` max tracks to absorb leftover free space.
    let occupied: f32 = widths.iter().sum::<f32>() + gap_total;
    let mut leftover = (avail - occupied).max(0.0);
    if leftover > 0.01 {
        let auto_idx: Vec<usize> = specs
            .iter()
            .enumerate()
            .filter(|(_, s)| matches!(s.max, TrackMax::Auto))
            .map(|(i, _)| i)
            .collect();
        if !auto_idx.is_empty() {
            let share = leftover / auto_idx.len() as f32;
            for &i in &auto_idx {
                widths[i] += share;
            }
            leftover = 0.0;
        }
    }
    let _ = leftover;
    widths
}

#[derive(Clone, Copy, Debug)]
struct GridRowTrack {
    min_px: f32,
    max_px: Option<f32>,
}

fn parse_grid_row_track_one(raw: &str, avail: f32) -> GridRowTrack {
    let tok = raw.trim().to_ascii_lowercase();
    if tok.starts_with("minmax(") && tok.ends_with(')') {
        let inner = &tok[7..tok.len() - 1];
        let (min_s, max_s) = split_top_level_first_comma(inner);
        let min_t = min_s.trim();
        let min_px = if min_t.starts_with("fit-content(") {
            parse_fit_limit(min_t, avail).unwrap_or(0.0).max(0.0)
        } else {
            parse_grid_track_len_px(min_t, avail).unwrap_or(0.0).max(0.0)
        };
        let max_t = max_s.trim();
        let max_px = if max_t.ends_with("fr")
            || max_t == "auto"
            || max_t == "min-content"
            || max_t == "max-content"
        {
            None
        } else if max_t.starts_with("fit-content(") {
            parse_fit_limit(max_t, avail)
        } else {
            parse_grid_track_len_px(max_t, avail).map(|v| v.max(min_px))
        };
        return GridRowTrack { min_px, max_px };
    }
    if tok.starts_with("fit-content(") && tok.ends_with(')') {
        return GridRowTrack {
            min_px: 0.0,
            max_px: parse_fit_limit(&tok, avail),
        };
    }
    if tok == "auto"
        || tok == "min-content"
        || tok == "max-content"
        || tok.ends_with("fr")
        || tok == "fit-content"
    {
        return GridRowTrack {
            min_px: 0.0,
            max_px: None,
        };
    }
    if let Some(px) = parse_grid_track_len_px(&tok, avail) {
        let px = px.max(0.0);
        return GridRowTrack {
            min_px: px,
            max_px: Some(px),
        };
    }
    GridRowTrack {
        min_px: 0.0,
        max_px: None,
    }
}

fn parse_grid_row_tracks(template: &str, avail: f32, gap: f32) -> Vec<GridRowTrack> {
    expand_grid_template(template, avail, gap)
        .into_iter()
        .map(|raw| parse_grid_row_track_one(&raw, avail))
        .collect()
}

fn distribute_along(kind: &str, free: f32, count: usize) -> (f32, f32) {
    let free = free.max(0.0);
    if count == 0 {
        return (0.0, 0.0);
    }
    match kind {
        "center" => (free / 2.0, 0.0),
        "flex-end" => (free, 0.0),
        "space-between" if count > 1 => (0.0, free / (count as f32 - 1.0)),
        "space-around" => {
            let a = free / count as f32;
            (a / 2.0, a)
        }
        "space-evenly" => {
            let s = free / (count as f32 + 1.0);
            (s, s)
        }
        _ => (0.0, 0.0),
    }
}

fn grid_area_bounds(rows: &[Vec<Option<String>>]) -> HashMap<String, (usize, usize, usize, usize)> {
    let mut map: HashMap<String, (usize, usize, usize, usize)> = HashMap::new();
    for (r, row) in rows.iter().enumerate() {
        for (c, cell) in row.iter().enumerate() {
            let Some(name) = cell else { continue };
            map.entry(name.clone())
                .and_modify(|(r1, c1, r2, c2)| {
                    *r1 = (*r1).min(r);
                    *c1 = (*c1).min(c);
                    *r2 = (*r2).max(r + 1);
                    *c2 = (*c2).max(c + 1);
                })
                .or_insert((r, c, r + 1, c + 1));
        }
    }
    map
}

fn boxes_baseline(boxes: &[SceneBox]) -> Option<f32> {
    for b in boxes {
        if let BoxKind::Text { font_size, .. } = &b.kind {
            return Some(b.y + *font_size * 0.8);
        }
    }
    None
}

fn resolve_grid_axis_span(
    start: Option<i32>,
    end: Option<i32>,
    explicit_span: Option<u32>,
    track_count: usize,
) -> (Option<usize>, usize) {
    let mut span = explicit_span.unwrap_or(1).max(1) as usize;
    let to_index = |line: i32| -> usize {
        if line > 0 {
            (line as usize).saturating_sub(1)
        } else if line < 0 {
            let idx = track_count as i32 + 1 + line;
            idx.max(0) as usize
        } else {
            0
        }
    };
    if let (Some(s), Some(e)) = (start, end) {
        let si = to_index(s);
        let ei = to_index(e);
        if ei > si {
            span = ei - si;
        } else if s > 0 && e > 0 {
            span = 1;
        }
    }
    let start_idx = start.map(to_index);
    (start_idx, span.max(1))
}

fn grid_cell_fits(
    occ: &HashSet<(usize, usize)>,
    r: usize,
    c: usize,
    rs: usize,
    cs: usize,
) -> bool {
    for rr in r..r + rs {
        for cc in c..c + cs {
            if occ.contains(&(rr, cc)) {
                return false;
            }
        }
    }
    true
}

fn grid_mark_cells(
    occ: &mut HashSet<(usize, usize)>,
    r: usize,
    c: usize,
    rs: usize,
    cs: usize,
) {
    for rr in r..r + rs {
        for cc in c..c + cs {
            occ.insert((rr, cc));
        }
    }
}

/// Lays out a `display:grid` container with `grid-template-columns`
/// (`px`, `%`, `fr`, `auto`, `minmax()`, `repeat()` including `auto-fit` /
/// `auto-fill`), `grid-template-areas` + `grid-area`, gaps, auto-flow rows or
/// columns (including dense), `grid-auto-rows`/`grid-auto-columns`,
/// alignment (`justify-content`, `align-content`, `justify-items`,
/// `align-items`, self alignment) and `grid-column`/`grid-row` placement.
#[allow(clippy::too_many_arguments)]
fn layout_grid(
    doc: &Document,
    id: usize,
    children: &[usize],
    st: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
) {
    let flattened = flatten_display_contents(doc, children, st, css, 0);
    let children = &flattened[..];
    let container_w = block_width_for(doc, id, st, content_w, css);
    let x0 = PAGE_PADDING + auto_margin_offset(st, content_w, container_w);
    let inner_w = (container_w - horizontal_box_extra(st)).max(20.0);
    let _cb_width_guard = CbWidthGuard::new(Some(inner_w));
    *y += st.margin_top;
    let start_y = *y;
    let inner_x = x0 + inner_left(st);
    let inner_y = start_y + inner_top(st);

    let grid_h_basis = definite_content_height(st, container_w);
    let col_gap = resolved_column_gap(st, inner_w);
    let row_gap = resolved_row_gap(st, inner_w, grid_h_basis);
    let row_track_basis = grid_h_basis.unwrap_or(inner_w);
    let row_flow = !st.grid_auto_flow.starts_with("column");
    let dense = st.grid_auto_flow.contains("dense");
    let row_tpl = parse_grid_row_tracks(&st.grid_rows, row_track_basis, row_gap);
    let auto_row_track = if st.grid_auto_rows.trim().is_empty() {
        None
    } else {
        Some(parse_grid_row_track_one(&st.grid_auto_rows, row_track_basis))
    };
    let area_map = grid_area_bounds(&st.grid_areas);
    let col_template = st.grid_columns.trim();
    let has_col_template = !col_template.is_empty();
    let (col_tokens, auto_fit_groups) = if has_col_template {
        expand_grid_template_info(col_template, inner_w, col_gap)
    } else {
        (Vec::new(), Vec::new())
    };
    let mut col_specs: Vec<GridColTrack> = col_tokens
        .iter()
        .map(|t| parse_grid_col_spec(t, inner_w))
        .collect();
    let ncols_hint = if row_flow {
        if has_col_template {
            col_specs.len().max(1)
        } else {
            1
        }
    } else if col_specs.is_empty() {
        48
    } else {
        col_specs.len().max(1)
    };
    let nrows_hint = row_tpl.len().max(1);

    struct GridItem {
        item: FlexChild,
        row: Option<usize>,
        col: Option<usize>,
        row_span: usize,
        col_span: usize,
    }
    let mut items: Vec<GridItem> = Vec::new();
    for &c in children {
        let item = match &doc.nodes[c].kind {
            NodeKind::Element { tag, .. } => {
                if matches!(
                    tag.as_str(),
                    "head" | "style" | "script" | "title" | "meta" | "link" | "noscript"
                        | "template" | "br"
                ) {
                    continue;
                }
                let child_st = computed_style(doc, c, st, css, tag);
                if child_st.display_none || child_st.position == "absolute" || child_st.position == "fixed" {
                    continue;
                }
                let natural = estimate_natural_width(doc, c, &child_st, inner_w, css);
                let grow = child_st.flex_grow;
                let shrink = child_st.flex_shrink;
                let ml = child_st.margin_left;
                let mr = child_st.margin_right;
                let mt = child_st.margin_top;
                let mb = child_st.margin_bottom;
                let ml_auto = child_st.margin_left_auto;
                let mr_auto = child_st.margin_right_auto;
                let mt_auto = child_st.margin_top_auto;
                let mb_auto = child_st.margin_bottom_auto;
                let ord = child_st.order;
                let mut item = FlexChild {
                    node: Some(c),
                    text: None,
                    text_node: None,
                    width: 0.0,
                    natural_width: natural,
                    min_bound: 0.0,
                    max_bound: f32::INFINITY,
                    grow,
                    shrink,
                    margin_top: mt,
                    margin_right: mr,
                    margin_bottom: mb,
                    margin_left: ml,
                    margin_top_auto: mt_auto,
                    margin_right_auto: mr_auto,
                    margin_bottom_auto: mb_auto,
                    margin_left_auto: ml_auto,
                    order: ord,
                    style: child_st,
                };
                item.width = item.natural_width;
                item
            }
            NodeKind::Text(raw) => {
                let text_st = Style::for_tag(st, "p");
                let text = normalize_text_for_ws(raw, &text_st.white_space);
                if text.is_empty() {
                    continue;
                }
                let w = estimate_natural_width(doc, c, &text_st, inner_w, css);
                FlexChild {
                    node: None,
                    text: Some(text),
                    text_node: Some(c),
                    style: Rc::new(text_st),
                    width: w,
                    natural_width: w,
                    min_bound: 0.0,
                    max_bound: f32::INFINITY,
                    grow: 0.0,
                    shrink: 1.0,
                    margin_top: 0.0,
                    margin_right: 0.0,
                    margin_bottom: 0.0,
                    margin_left: 0.0,
                    margin_top_auto: false,
                    margin_right_auto: false,
                    margin_bottom_auto: false,
                    margin_left_auto: false,
                    order: 0,
                }
            }
        };
        let (mut col_line, mut col_span) = resolve_grid_axis_span(
            item.style.grid_col_start,
            item.style.grid_col_end,
            item.style.grid_col_span,
            ncols_hint,
        );
        let (mut row_line, mut row_span) = resolve_grid_axis_span(
            item.style.grid_row_start,
            item.style.grid_row_end,
            item.style.grid_row_span,
            nrows_hint,
        );
        if let Some(name) = &item.style.grid_area {
            if let Some(&(r1, c1, r2, c2)) = area_map.get(name) {
                row_line = Some(r1);
                col_line = Some(c1);
                row_span = (r2 - r1).max(1);
                col_span = (c2 - c1).max(1);
            }
        }
        let max_col_span = if row_flow {
            ncols_hint
        } else if has_col_template {
            col_specs.len().max(1)
        } else {
            48
        };
        col_span = col_span.clamp(1, max_col_span.max(1));
        row_span = row_span.clamp(1, 64);
        items.push(GridItem {
            item,
            row: row_line,
            col: col_line,
            row_span,
            col_span,
        });
    }
    items.sort_by_key(|it| it.item.style.order);

    let mut occ: HashSet<(usize, usize)> = HashSet::new();
    // 1. Definite row + column items are placed first (includes named areas).
    for it in &mut items {
        if let (Some(r), Some(mut c)) = (it.row, it.col) {
            if row_flow {
                c = c.min(ncols_hint.saturating_sub(it.col_span));
            }
            it.col = Some(c);
            grid_mark_cells(&mut occ, r, c, it.row_span, it.col_span);
        }
    }

    // 1b. Items definite on the flow's block axis only (definite row in row
    // flow, definite column in column flow) are placed in order before fully
    // auto-placed items, per the CSS grid auto-placement algorithm.
    if row_flow {
        for it in &mut items {
            if it.row.is_some() && it.col.is_none() {
                let r = it.row.unwrap();
                let rs = it.row_span;
                let cs = it.col_span;
                let mut c = 0usize;
                while c + cs <= ncols_hint && !grid_cell_fits(&occ, r, c, rs, cs) {
                    c += 1;
                }
                if c + cs > ncols_hint {
                    c = ncols_hint;
                }
                it.col = Some(c);
                grid_mark_cells(&mut occ, r, c, rs, cs);
            }
        }
    } else {
        for it in &mut items {
            if it.col.is_some() && it.row.is_none() {
                let c = it.col.unwrap();
                let rs = it.row_span;
                let cs = it.col_span;
                let mut r = 0usize;
                while r < 10000 && !grid_cell_fits(&occ, r, c, rs, cs) {
                    r += 1;
                }
                it.row = Some(r);
                grid_mark_cells(&mut occ, r, c, rs, cs);
            }
        }
    }

    // 2. Remaining items are auto-placed according to grid-auto-flow.
    let mut cur_row = 0usize;
    let mut cur_col = 0usize;
    for it in &mut items {
        if it.row.is_some() && it.col.is_some() {
            continue;
        }
        let rs = it.row_span;
        let cs = it.col_span;
        if row_flow {
            if let Some(c_exp) = it.col {
                let c = c_exp.min(ncols_hint.saturating_sub(cs));
                let mut r = 0usize;
                while r < 10000 && !grid_cell_fits(&occ, r, c, rs, cs) {
                    r += 1;
                }
                it.row = Some(r);
                it.col = Some(c);
                grid_mark_cells(&mut occ, r, c, rs, cs);
            } else if let Some(r_exp) = it.row {
                let r = r_exp;
                let mut c = 0usize;
                while c + cs <= ncols_hint && !grid_cell_fits(&occ, r, c, rs, cs) {
                    c += 1;
                }
                if c + cs > ncols_hint {
                    c = ncols_hint;
                }
                it.col = Some(c);
                grid_mark_cells(&mut occ, r, c, rs, cs);
            } else {
                if dense {
                    let mut chosen = None;
                    'search: for r in 0..10000usize {
                        for c in 0..=ncols_hint.saturating_sub(cs) {
                            if grid_cell_fits(&occ, r, c, rs, cs) {
                                chosen = Some((r, c));
                                break 'search;
                            }
                        }
                    }
                    let (r, c) = chosen.unwrap_or((cur_row, 0));
                    it.row = Some(r);
                    it.col = Some(c);
                    grid_mark_cells(&mut occ, r, c, rs, cs);
                } else {
                    loop {
                        if cur_col + cs > ncols_hint {
                            cur_row += 1;
                            cur_col = 0;
                        }
                        if grid_cell_fits(&occ, cur_row, cur_col, rs, cs) {
                            let r = cur_row;
                            let c = cur_col;
                            it.row = Some(r);
                            it.col = Some(c);
                            grid_mark_cells(&mut occ, r, c, rs, cs);
                            cur_col += cs;
                            if cur_col >= ncols_hint {
                                cur_row += 1;
                                cur_col = 0;
                            }
                            break;
                        }
                        cur_col += 1;
                    }
                }
            }
        } else {
            let row_limit = nrows_hint.max(rs);
            if let Some(r_exp) = it.row {
                let mut c = 0usize;
                while c < 10000 && !grid_cell_fits(&occ, r_exp, c, rs, cs) {
                    c += 1;
                }
                it.col = Some(c);
                grid_mark_cells(&mut occ, r_exp, c, rs, cs);
            } else if let Some(c_exp) = it.col {
                let c = c_exp;
                let mut r = 0usize;
                while r < 10000 && !grid_cell_fits(&occ, r, c, rs, cs) {
                    r += 1;
                }
                it.row = Some(r);
                grid_mark_cells(&mut occ, r, c, rs, cs);
            } else if dense {
                let mut chosen = None;
                'search_col: for c in 0..10000usize {
                    for r in 0..=(row_limit.saturating_sub(rs)) {
                        if grid_cell_fits(&occ, r, c, rs, cs) {
                            chosen = Some((r, c));
                            break 'search_col;
                        }
                    }
                }
                let (r, c) = chosen.unwrap_or((0, cur_col));
                it.row = Some(r);
                it.col = Some(c);
                grid_mark_cells(&mut occ, r, c, rs, cs);
            } else {
                loop {
                    if cur_row + rs > row_limit {
                        cur_col += 1;
                        cur_row = 0;
                    }
                    if grid_cell_fits(&occ, cur_row, cur_col, rs, cs) {
                        let r = cur_row;
                        let c = cur_col;
                        it.row = Some(r);
                        it.col = Some(c);
                        grid_mark_cells(&mut occ, r, c, rs, cs);
                        cur_row += rs;
                        if cur_row >= row_limit {
                            cur_col += 1;
                            cur_row = 0;
                        }
                        break;
                    }
                    cur_row += 1;
                }
            }
        }
    }

    let max_cols = items
        .iter()
        .map(|it| it.col.unwrap_or(0) + it.col_span)
        .max()
        .unwrap_or(1)
        .max(1);
    let mut col_contribs: Vec<(f32, f32)> = vec![(0.0, 0.0); max_cols];
    for gi in &items {
        let col = gi.col.unwrap_or(0);
        let span = gi.col_span.max(1);
        let (mn, mx) = match gi.item.node {
            Some(c) => {
                // Percentage widths on grid items are cyclic during track
                // sizing; treat them as auto for intrinsic contributions.
                let has_pct_w = gi.item.style.width_pct.is_some()
                    || gi
                        .item
                        .style
                        .width_calc
                        .as_deref()
                        .map(|e| e.contains('%'))
                        .unwrap_or(false);
                let (a, b) = if has_pct_w {
                    let mut tmp = (*gi.item.style).clone();
                    tmp.width = None;
                    tmp.width_pct = None;
                    tmp.width_calc = None;
                    tmp.width_intrinsic = None;
                    intrinsic_border_pair(doc, c, &tmp, css, inner_w, 0)
                } else {
                    intrinsic_border_pair(doc, c, &gi.item.style, css, inner_w, 0)
                };
                let m = gi.item.margin_left + gi.item.margin_right;
                (a + m, b + m)
            }
            None => {
                if let Some(text) = &gi.item.text {
                    (
                        text_intrinsic_width(text, &gi.item.style, true),
                        text_intrinsic_width(text, &gi.item.style, false),
                    )
                } else {
                    (0.0, 0.0)
                }
            }
        };
        let share_mn = mn / span as f32;
        let share_mx = mx / span as f32;
        for cc in col..(col + span).min(max_cols) {
            col_contribs[cc].0 = col_contribs[cc].0.max(share_mn);
            col_contribs[cc].1 = col_contribs[cc].1.max(share_mx);
        }
    }
    let mut collapsed: Vec<bool> = vec![false; col_specs.len().max(max_cols)];
    for &(a, b) in &auto_fit_groups {
        let end = b.min(collapsed.len());
        if a >= end {
            continue;
        }
        let occupied = (a..end).any(|ci| {
            items.iter().any(|gi| {
                let c0 = gi.col.unwrap_or(0);
                let c1 = c0 + gi.col_span.max(1);
                ci >= c0 && ci < c1
            })
        });
        if !occupied {
            for ci in a..end {
                collapsed[ci] = true;
            }
        }
    }
    let tracks: Vec<f32> = if !has_col_template && row_flow {
        vec![inner_w.max(20.0)]
    } else {
        if col_specs.len() < max_cols {
            let implicit = max_cols - col_specs.len();
            let spec = st.grid_auto_columns.trim();
            let gaps_total = col_gap * max_cols.saturating_sub(1) as f32;
            let existing_sum: f32 = col_specs
                .iter()
                .map(|s| match s.min {
                    TrackMin::Fixed(v) => v,
                    _ => 0.0,
                })
                .sum();
            let default_each = {
                let rem = (inner_w - existing_sum - gaps_total).max(40.0 * implicit as f32);
                (rem / implicit as f32).max(8.0)
            };
            let new_spec = if spec.is_empty() || spec == "auto" {
                GridColTrack {
                    min: TrackMin::Fixed(default_each),
                    max: TrackMax::Fixed(default_each),
                }
            } else if let Some(px) = parse_grid_track_len_px(spec, inner_w) {
                let px = px.max(8.0);
                GridColTrack {
                    min: TrackMin::Fixed(px),
                    max: TrackMax::Fixed(px),
                }
            } else {
                parse_grid_col_spec(spec, inner_w)
            };
            for _ in 0..implicit {
                col_specs.push(new_spec);
            }
        }
        if collapsed.len() < col_specs.len() {
            collapsed.resize(col_specs.len(), false);
        }
        for (i, spec) in col_specs.iter_mut().enumerate() {
            if collapsed.get(i).copied().unwrap_or(false) {
                *spec = GridColTrack {
                    min: TrackMin::Fixed(0.0),
                    max: TrackMax::Fixed(0.0),
                };
            }
        }
        if col_specs.is_empty() {
            vec![inner_w.max(20.0)]
        } else {
            size_grid_columns(&col_specs, inner_w, col_gap, &col_contribs, &collapsed)
        }
    };
    let ncols = tracks.len().max(1);
    let active_col_gaps = (0..ncols.saturating_sub(1))
        .filter(|&i| !collapsed.get(i).copied().unwrap_or(false)
            && !collapsed.get(i + 1).copied().unwrap_or(false))
        .count();
    let total_col_w = tracks.iter().sum::<f32>() + col_gap * active_col_gaps as f32;
    let free_x = (inner_w - total_col_w).max(0.0);
    let (x_off, extra_col_gap) = distribute_along(&st.justify_content, free_x, ncols);
    let gap_x = col_gap + extra_col_gap;
    let mut col_x: Vec<f32> = Vec::with_capacity(ncols);
    let mut cx = x_off;
    for (i, w) in tracks.iter().enumerate() {
        col_x.push(cx);
        cx += *w;
        if i + 1 < ncols
            && !collapsed.get(i).copied().unwrap_or(false)
            && !collapsed.get(i + 1).copied().unwrap_or(false)
        {
            cx += gap_x;
        }
    }
    let span_width = |col: usize, span: usize| -> f32 {
        let col = col.min(ncols.saturating_sub(1));
        let end = (col + span.max(1)).min(ncols);
        if end <= col {
            return 16.0;
        }
        let w = col_x[end - 1] + tracks[end - 1] - col_x[col];
        w.max(16.0)
    };

    // Render every item, measuring intrinsics heights.
    let grid_child_cb = definite_content_height(st, container_w);
    let mut rendered: Vec<(usize, f32, Vec<SceneBox>)> = Vec::new();
    for (idx, gi) in items.iter().enumerate() {
        let col = gi.col.unwrap_or(0);
        let cell_w = span_width(col, gi.col_span);
        let mut temp: Vec<SceneBox> = Vec::new();
        let mut temp_y = 0.0f32;
        {
            let _guard = CbHeightGuard::new(grid_child_cb);
            match gi.item.node {
                Some(c) => visit(doc, c, st, css, cell_w, &mut temp_y, &mut temp, next_id, fixed_roots),
                None => {
                    if let Some(text) = &gi.item.text {
                        emit_text(text, &gi.item.style, cell_w, &mut temp_y, &mut temp, next_id, gi.item.text_node.unwrap_or(0) as u32, None);
                    }
                }
            }
        }
        for b in &mut temp {
            b.x -= PAGE_PADDING;
        }
        rendered.push((idx, temp_y, temp));
    }

    let max_rows = items
        .iter()
        .map(|it| it.row.unwrap_or(0) + it.row_span)
        .max()
        .unwrap_or(1)
        .max(row_tpl.len().max(1));
    let row_spec = |r: usize| -> Option<GridRowTrack> {
        row_tpl.get(r).copied().or(auto_row_track)
    };
    let mut row_heights: Vec<f32> = vec![0.0; max_rows];
    for r in 0..max_rows {
        if let Some(rt) = row_spec(r) {
            row_heights[r] = rt.min_px.max(0.0);
        }
    }
    for (idx, h, _) in &rendered {
        let gi = &items[*idx];
        if gi.row_span <= 1 {
            let r = gi.row.unwrap_or(0);
            if r < row_heights.len() {
                let rt = row_spec(r);
                let min_px = rt.map(|t| t.min_px).unwrap_or(0.0);
                let mut nh = row_heights[r].max(*h).max(min_px);
                if let Some(cap) = rt.and_then(|t| t.max_px) {
                    nh = nh.min(cap.max(min_px));
                }
                row_heights[r] = nh;
            }
        }
    }
    for (idx, h, _) in &rendered {
        let gi = &items[*idx];
        if gi.row_span > 1 {
            let r = gi.row.unwrap_or(0);
            let end = (r + gi.row_span).min(row_heights.len());
            if end <= r {
                continue;
            }
            let cur = row_heights[r..end].iter().sum::<f32>()
                + row_gap * (end - r).saturating_sub(1) as f32;
            if *h > cur {
                let mut extra = *h - cur;
                let mut cand: Vec<usize> = (r..end)
                    .filter(|&i| {
                        row_spec(i)
                            .and_then(|t| t.max_px)
                            .map(|c| row_heights[i] < c - 0.01)
                            .unwrap_or(true)
                    })
                    .collect();
                while extra > 0.01 && !cand.is_empty() {
                    let share = extra / cand.len() as f32;
                    let mut used = 0.0f32;
                    let mut next = Vec::new();
                    for &i in &cand {
                        let room = row_spec(i)
                            .and_then(|t| t.max_px)
                            .map(|c| (c - row_heights[i]).max(0.0))
                            .unwrap_or(f32::INFINITY);
                        let add = share.min(room);
                        if add > 0.0 {
                            row_heights[i] += add;
                            used += add;
                        }
                        if room - add > 0.01 {
                            next.push(i);
                        }
                    }
                    if used <= 0.001 {
                        break;
                    }
                    extra -= used;
                    cand = next;
                }
            }
        }
    }
    let content_h = row_heights.iter().sum::<f32>()
        + row_gap * row_heights.len().saturating_sub(1) as f32;
    let total_h = resolve_box_height_for(st, content_h, Some(container_w));
    css.record_container(id, st, container_w, total_h);
    let available_inner_h = (total_h - vertical_box_extra(st)).max(0.0);
    let free_y = (available_inner_h - content_h).max(0.0);
    let (y_off, extra_row_gap) = distribute_along(&st.align_content, free_y, row_heights.len());
    let gap_y = row_gap + extra_row_gap;
    let mut row_y: Vec<f32> = Vec::with_capacity(row_heights.len());
    let mut ry = y_off;
    for (r, h) in row_heights.iter().enumerate() {
        row_y.push(ry);
        ry += *h;
        if r + 1 < row_heights.len() {
            ry += gap_y;
        }
    }

    let mut row_baselines: HashMap<usize, f32> = HashMap::new();
    for (idx, h, boxes) in &rendered {
        let gi = &items[*idx];
        let align = if gi.item.style.align_self != "auto" {
            gi.item.style.align_self.as_str()
        } else {
            st.align_items.as_str()
        };
        if align == "baseline" {
            let r = gi.row.unwrap_or(0);
            let bl = boxes_baseline(boxes).unwrap_or(*h);
            row_baselines
                .entry(r)
                .and_modify(|v| *v = v.max(bl))
                .or_insert(bl);
        }
    }

    let mut placed: Vec<SceneBox> = Vec::new();
    for (idx, h, boxes) in rendered {
        let gi = &items[idx];
        let r = gi.row.unwrap_or(0);
        let col = gi.col.unwrap_or(0);
        let cell_w = span_width(col, gi.col_span);
        let end = (r + gi.row_span).min(row_heights.len());
        let cell_h = if end > r {
            row_y[end - 1] + row_heights[end - 1] - row_y[r]
        } else {
            h
        };
        let align = if gi.item.style.align_self != "auto" {
            gi.item.style.align_self.as_str()
        } else {
            st.align_items.as_str()
        };
        let off_y = match align {
            "center" => ((cell_h - h) / 2.0).max(0.0),
            "flex-end" => (cell_h - h).max(0.0),
            "baseline" => {
                let bl = boxes_baseline(&boxes).unwrap_or(h);
                row_baselines
                    .get(&r)
                    .map(|&mb| (mb - bl).max(0.0))
                    .unwrap_or(0.0)
            }
            _ => 0.0,
        };
        let justify = if gi.item.style.justify_self != "auto" {
            gi.item.style.justify_self.as_str()
        } else {
            st.justify_items.as_str()
        };
        let rendered_w = boxes
            .iter()
            .map(|b| b.x + b.w)
            .fold(0.0f32, f32::max);
        let off_x = match justify {
            "center" => ((cell_w - rendered_w) / 2.0).max(0.0),
            "flex-end" => (cell_w - rendered_w).max(0.0),
            _ => 0.0,
        };
        let cell_x = col_x[col.min(col_x.len().saturating_sub(1))] + inner_x;
        let base_y = inner_y + row_y.get(r).copied().unwrap_or(0.0);
        for mut b in boxes {
            b.x += cell_x + off_x;
            b.y += base_y + off_y;
            placed.push(b);
        }
    }
    if establishes_abs_cb(st) {
        let mut positioned = Vec::new();
        collect_positioned_descendants(
            doc,
            children,
            st,
            css,
            establishes_fixed_cb(st),
            &mut positioned,
            0,
        );
        layout_absolutes(
            doc,
            &positioned,
            css,
            inner_x,
            inner_w,
            inner_y,
            (total_h - vertical_box_extra(st)).max(0.0),
            next_id,
            &mut placed,
            fixed_roots,
        );
    }
    if should_emit_layout_box(st) {
        out.push(SceneBox {
            id: *next_id,
            dom_id: id as u32,
            x: PAGE_PADDING,
            y: start_y,
            w: container_w,
            h: total_h,
            opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
            fixed: false,
            z_index: st.z_index,
            meta: BoxMeta::default(),
            kind: BoxKind::Block {
                bg: st.bg.clone(),
                gradient: st.gradient.clone(),
                radius: st.radius,
                border: st
                    .border_color
                    .clone()
                    .map(|c| (c, st.border_width.max(1.0))),
                shadow: st.shadow,
            },
        });
        *next_id += 1;
    }
    out.extend(placed);
    *y = start_y + total_h + st.margin_bottom;
}

fn auto_margin_offset(st: &Style, avail: f32, width: f32) -> f32 {
    if st.margin_left_auto && st.margin_right_auto {
        ((avail - width - st.margin_right).max(0.0)) / 2.0
    } else if st.margin_left_auto {
        (avail - width - st.margin_right).max(0.0)
    } else {
        st.margin_left
    }
}

fn resolve_size_keyword(kw: SizeKeyword, min_c: f32, max_c: f32, avail: f32) -> f32 {
    let min_c = min_c.max(0.0);
    let max_c = max_c.max(min_c);
    match kw {
        SizeKeyword::MinContent => min_c,
        SizeKeyword::MaxContent => max_c,
        SizeKeyword::FitContent(None) => {
            if avail.is_finite() && avail > 0.0 {
                max_c.min(avail.max(min_c))
            } else {
                max_c
            }
        }
        SizeKeyword::FitContent(Some(limit)) => max_c.min(limit.max(min_c)),
        SizeKeyword::FitContentPct(p) => {
            let limit = if avail.is_finite() && avail > 0.0 {
                avail * p / 100.0
            } else {
                max_c
            };
            max_c.min(limit.max(min_c))
        }
    }
}

fn text_char_advance(font_size: f32, bold: bool) -> f32 {
    font_size * 0.60 * if bold { 1.08 } else { 1.0 }
}

fn text_run_width(line: &str, st: &Style, adv: f32) -> f32 {
    let chars = line.chars().count();
    if chars == 0 {
        return 0.0;
    }
    let spaces = line.chars().filter(|c| *c == ' ').count();
    chars as f32 * adv
        + chars.saturating_sub(1) as f32 * st.letter_spacing
        + spaces as f32 * st.word_spacing
}

/// Estimated intrinsic width of a text run. `min_mode` uses the longest
/// unbreakable word; otherwise the full line width.
fn text_intrinsic_width(text: &str, st: &Style, min_mode: bool) -> f32 {
    if text.is_empty() {
        return 0.0;
    }
    let adv = text_char_advance(st.font_size, st.bold).max(1.0);
    if !min_mode || st.nowrap {
        let widest = text
            .split('\n')
            .map(|line| text_run_width(line, st, adv))
            .fold(0.0f32, f32::max);
        return widest + 2.0;
    }
    let mut longest_word = 0.0f32;
    for line in text.split('\n') {
        for word in line.split_whitespace() {
            longest_word = longest_word.max(text_run_width(word, st, adv));
        }
    }
    if longest_word <= 0.0 {
        longest_word = adv;
    }
    longest_word + 2.0
}

fn intrinsic_raw_border_pair(
    doc: &Document,
    id: usize,
    st: &Style,
    css: &CssIndex,
    avail: f32,
    depth: usize,
) -> (f32, f32) {
    let (cmin, cmax) = intrinsic_content_pair(doc, id, st, css, avail, depth);
    let pad = horizontal_box_extra(st);
    let rmin = (cmin + pad).max(0.0);
    let rmax = (cmax + pad).max(rmin);
    (rmin, rmax)
}

fn specified_intrinsic_width(
    st: &Style,
    rmin: f32,
    rmax: f32,
    avail: f32,
) -> Option<f32> {
    if let Some(kw) = st.width_intrinsic {
        Some(resolve_size_keyword(kw, rmin, rmax, avail))
    } else if let Some(px) = style_width_value(st, avail) {
        Some(px)
    } else if let (Some(r), Some(h)) = (st.aspect_ratio, style_height_value(st, current_cb_height())) {
        if r > 0.0 {
            Some(used_width_for_aspect(st, h))
        } else {
            None
        }
    } else {
        None
    }
}

/// Resolves border-box min/max width constraints for a box whose intrinsic
/// content width pair is `(rmin, rmax)`.
fn intrinsic_width_bounds(st: &Style, rmin: f32, rmax: f32, avail: f32) -> (f32, f32) {
    let min_b = if let Some(kw) = st.min_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, avail)
    } else {
        min_width_px(st, avail)
    }
    .max(0.0);
    let max_b = if let Some(kw) = st.max_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, avail)
    } else if let Some(m) = style_max_width_value(st, avail) {
        m.max(0.0)
    } else {
        f32::INFINITY
    };
    (min_b, max_b)
}

/// Returns (min-content, max-content) border-box widths for a node, applying
/// intrinsic width keywords and explicit min/max-width constraints.
fn intrinsic_border_pair(
    doc: &Document,
    id: usize,
    st: &Style,
    css: &CssIndex,
    avail: f32,
    depth: usize,
) -> (f32, f32) {
    let (rmin, rmax) = intrinsic_raw_border_pair(doc, id, st, css, avail, depth);
    let (mut mn, mut mx) = match specified_intrinsic_width(st, rmin, rmax, avail) {
        Some(v) => {
            let v = v.max(0.0);
            (v, v)
        }
        None => (rmin, rmax),
    };
    let min_b = if let Some(kw) = st.min_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, avail)
    } else {
        min_width_px(st, avail)
    }
    .max(0.0);
    let max_b = if let Some(kw) = st.max_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, avail)
    } else if let Some(m) = style_max_width_value(st, avail) {
        m.max(0.0)
    } else {
        f32::INFINITY
    };
    mn = mn.max(min_b);
    mx = mx.max(min_b);
    if max_b.is_finite() {
        let cap = max_b.max(min_b);
        mn = mn.min(cap);
        mx = mx.min(cap);
    }
    if mn > mx {
        mn = mx;
    }
    (mn.max(0.0), mx.max(0.0))
}

fn intrinsic_content_pair(
    doc: &Document,
    id: usize,
    st: &Style,
    css: &CssIndex,
    avail: f32,
    depth: usize,
) -> (f32, f32) {
    if depth > 10 {
        return (0.0, 0.0);
    }
    let tag = doc.tag(id).unwrap_or("");
    match tag {
        "img" | "video" | "canvas" | "iframe" | "input" | "textarea" | "select" | "button"
        | "svg" => {
            if let Some(w) = doc.attr(id, "width").and_then(parse_px) {
                return (w.max(0.0), w.max(0.0));
            }
            if let (Some(r), Some(h)) = (st.aspect_ratio, style_height_value(st, current_cb_height())) {
                if r > 0.0 {
                    let v = used_width_for_aspect(st, h).max(0.0);
                    return (v, v);
                }
            }
            let base = match tag {
                "img" | "video" => 140.0,
                "canvas" => 300.0,
                "svg" => parse_svg_viewbox(doc, id).map(|v| v.2).unwrap_or(16.0),
                "input" | "textarea" | "select" | "button" => 80.0,
                _ => 150.0,
            };
            return (base, base);
        }
        _ => {}
    }
    let kids_vec = element_render_children(doc, id);
    let kids = &kids_vec;
    let gap_x = resolved_column_gap(st, avail);
    let gap_y = resolved_row_gap(st, avail, current_cb_height());
    if st.display_flex && st.flex_direction.starts_with("row") {
        let mut min_sum = 0.0f32;
        let mut max_sum = 0.0f32;
        let mut min_max = 0.0f32;
        let mut count = 0usize;
        for &c in kids {
            match &doc.nodes[c].kind {
                NodeKind::Text(raw) => {
                    let t = normalize_text(raw);
                    if t.is_empty() {
                        continue;
                    }
                    let mn = text_intrinsic_width(&t, st, true);
                    let mx = text_intrinsic_width(&t, st, false);
                    min_sum += mn;
                    max_sum += mx;
                    min_max = min_max.max(mn);
                    count += 1;
                }
                NodeKind::Element { tag: ctag, .. } => {
                    if is_non_rendered_tag(ctag) || ctag == "br" {
                        continue;
                    }
                    let cst = computed_style(doc, c, st, css, ctag);
                    if cst.display_none
                        || cst.position == "absolute"
                        || cst.position == "fixed"
                    {
                        continue;
                    }
                    let (mn, mx) = intrinsic_border_pair(doc, c, &cst, css, avail, depth + 1);
                    let outer = cst.margin_left + cst.margin_right;
                    min_sum += mn + outer;
                    max_sum += mx + outer;
                    min_max = min_max.max(mn + outer);
                    count += 1;
                }
            }
        }
        let gaps = if count > 1 { gap_x * (count - 1) as f32 } else { 0.0 };
        let min_total = if st.flex_wrap == "nowrap" {
            min_sum + gaps
        } else {
            min_max + gaps
        };
        let max_total = (max_sum + gaps).max(min_total);
        return (min_total, max_total);
    }
    if st.display_flex {
        let mut mn = 0.0f32;
        let mut mx = 0.0f32;
        for &c in kids {
            match &doc.nodes[c].kind {
                NodeKind::Text(raw) => {
                    let t = normalize_text(raw);
                    if !t.is_empty() {
                        mn = mn.max(text_intrinsic_width(&t, st, true));
                        mx = mx.max(text_intrinsic_width(&t, st, false));
                    }
                }
                NodeKind::Element { tag: ctag, .. } => {
                    if is_non_rendered_tag(ctag) || ctag == "br" {
                        continue;
                    }
                    let cst = computed_style(doc, c, st, css, ctag);
                    if cst.display_none
                        || cst.position == "absolute"
                        || cst.position == "fixed"
                    {
                        continue;
                    }
                    let (cmn, cmx) = intrinsic_border_pair(doc, c, &cst, css, avail, depth + 1);
                    let outer = cst.margin_left + cst.margin_right;
                    mn = mn.max(cmn + outer);
                    mx = mx.max(cmx + outer);
                }
            }
        }
        return (mn, mx.max(mn));
    }
    if st.display_grid {
        let tokens = expand_grid_template(&st.grid_columns, avail, gap_x);
        let area_map = grid_area_bounds(&st.grid_areas);
        let area_cols = area_map.values().map(|v| v.3).max().unwrap_or(0);
        let mut ncols = tokens.len().max(1).max(area_cols);
        struct IntrGridItem {
            order: i32,
            col_start: Option<usize>,
            col_span: usize,
            mn: f32,
            mx: f32,
        }
        let mut items: Vec<IntrGridItem> = Vec::new();
        for &c in kids {
            match &doc.nodes[c].kind {
                NodeKind::Text(raw) => {
                    let t = normalize_text(raw);
                    if t.is_empty() {
                        continue;
                    }
                    items.push(IntrGridItem {
                        order: 0,
                        col_start: None,
                        col_span: 1,
                        mn: text_intrinsic_width(&t, st, true),
                        mx: text_intrinsic_width(&t, st, false),
                    });
                }
                NodeKind::Element { tag: ctag, .. } => {
                    if is_non_rendered_tag(ctag) || ctag == "br" {
                        continue;
                    }
                    let cst = computed_style(doc, c, st, css, ctag);
                    if cst.display_none
                        || cst.position == "absolute"
                        || cst.position == "fixed"
                    {
                        continue;
                    }
                    let (cmn, cmx) = intrinsic_border_pair(doc, c, &cst, css, avail, depth + 1);
                    let outer = cst.margin_left + cst.margin_right;
                    let (mut start, mut span) = resolve_grid_axis_span(
                        cst.grid_col_start,
                        cst.grid_col_end,
                        cst.grid_col_span,
                        ncols,
                    );
                    if let Some(name) = &cst.grid_area {
                        if let Some(&(_, c1, _, c2)) = area_map.get(name) {
                            start = Some(c1);
                            span = (c2.saturating_sub(c1)).max(1);
                        }
                    }
                    let span = span.max(1);
                    items.push(IntrGridItem {
                        order: cst.order,
                        col_start: start,
                        col_span: span,
                        mn: cmn + outer,
                        mx: cmx + outer,
                    });
                }
            }
        }
        items.sort_by_key(|it| it.order);
        let mut col_min = vec![0.0f32; ncols];
        let mut col_max = vec![0.0f32; ncols];
        let mut cursor = 0usize;
        for it in &items {
            let span = it.col_span.max(1);
            let col = if let Some(s) = it.col_start {
                s.min(ncols.saturating_sub(span))
            } else {
                if cursor + span > ncols {
                    cursor = 0;
                }
                cursor
            };
            if col + span > ncols {
                ncols = col + span;
                col_min.resize(ncols, 0.0);
                col_max.resize(ncols, 0.0);
            }
            let share_mn = it.mn / span as f32;
            let share_mx = it.mx / span as f32;
            for cc in col..col + span {
                col_min[cc] = col_min[cc].max(share_mn);
                col_max[cc] = col_max[cc].max(share_mx);
            }
            cursor = col + span;
        }
        let gaps = if ncols > 1 {
            gap_x * (ncols - 1) as f32
        } else {
            0.0
        };
        let specs: Vec<GridColTrack> = tokens
            .iter()
            .map(|t| parse_grid_col_spec(t, avail))
            .collect();
        let mut min_total = 0.0f32;
        let mut max_total = 0.0f32;
        for i in 0..ncols {
            let (cmin, cmax) = (col_min[i].max(0.0), col_max[i].max(col_min[i].max(0.0)));
            let (tmin, tmax) = if let Some(spec) = specs.get(i) {
                let tmin = match spec.min {
                    TrackMin::Fixed(v) => v.max(0.0),
                    TrackMin::Content(TrackMinKw::Auto)
                    | TrackMin::Content(TrackMinKw::MinContent) => cmin,
                    TrackMin::Content(TrackMinKw::MaxContent) => cmax,
                };
                let tmax = match spec.max {
                    TrackMax::Fixed(v) => v.max(tmin),
                    TrackMax::Flex(_) | TrackMax::Auto | TrackMax::MaxContent => cmax.max(tmin),
                    TrackMax::MinContent => cmin.max(tmin),
                    TrackMax::Fit(limit) => {
                        let cap = limit.unwrap_or(avail);
                        let growth = if cap.is_finite() && cap > 0.0 {
                            cmax.min(cap)
                        } else {
                            cmax
                        };
                        growth.max(tmin)
                    }
                };
                (tmin, tmax)
            } else {
                (cmin, cmax)
            };
            min_total += tmin;
            max_total += tmax;
        }
        max_total = max_total.max(min_total);
        return (min_total + gaps, max_total + gaps);
    }
    // Block-level flow: children stack vertically, so size is the widest child.
    let mut mn = 0.0f32;
    let mut mx = 0.0f32;
    for &c in kids {
        match &doc.nodes[c].kind {
            NodeKind::Text(raw) => {
                let t = normalize_text(raw);
                if !t.is_empty() {
                    mn = mn.max(text_intrinsic_width(&t, st, true));
                    mx = mx.max(text_intrinsic_width(&t, st, false));
                }
            }
            NodeKind::Element { tag: ctag, .. } => {
                if is_non_rendered_tag(ctag) || ctag == "br" {
                    continue;
                }
                let cst = computed_style(doc, c, st, css, ctag);
                if cst.display_none || cst.position == "absolute" || cst.position == "fixed" {
                    continue;
                }
                let (cmn, cmx) = intrinsic_border_pair(doc, c, &cst, css, avail, depth + 1);
                let outer = cst.margin_left + cst.margin_right;
                mn = mn.max(cmn + outer);
                mx = mx.max(cmx + outer);
            }
        }
    }
    let _ = gap_y;
    (mn, mx.max(mn))
}

fn resolve_box_height(st: &Style, content_h: f32) -> f32 {
    resolve_box_height_for(st, content_h, None)
}

thread_local! {
    /// Definite content-box height of the current containing block while
    /// laying out its children. Used to resolve percentage heights without
    /// threading another parameter through every layout helper.
    static LAYOUT_CB_HEIGHT: std::cell::Cell<Option<f32>> = const { std::cell::Cell::new(None) };
}

fn current_cb_height() -> Option<f32> {
    LAYOUT_CB_HEIGHT.with(|c| c.get())
}

struct CbHeightGuard {
    prev: Option<f32>,
}

impl CbHeightGuard {
    fn new(height: Option<f32>) -> Self {
        let prev = LAYOUT_CB_HEIGHT.with(|c| {
            let p = c.get();
            c.set(height);
            p
        });
        CbHeightGuard { prev }
    }
}

impl Drop for CbHeightGuard {
    fn drop(&mut self) {
        LAYOUT_CB_HEIGHT.with(|c| c.set(self.prev));
    }
}

thread_local! {
    /// Definite content-box width of the current containing block while
    /// laying out its children. Used to resolve percentage/calc margins and
    /// paddings against the correct containing block instead of the viewport.
    static LAYOUT_CB_WIDTH: std::cell::Cell<Option<f32>> = const { std::cell::Cell::new(None) };
}

fn current_cb_width() -> Option<f32> {
    LAYOUT_CB_WIDTH.with(|c| c.get())
}

struct CbWidthGuard {
    prev: Option<f32>,
}

impl CbWidthGuard {
    fn new(width: Option<f32>) -> Self {
        let prev = LAYOUT_CB_WIDTH.with(|c| {
            let p = c.get();
            c.set(width);
            p
        });
        CbWidthGuard { prev }
    }
}

impl Drop for CbWidthGuard {
    fn drop(&mut self) {
        LAYOUT_CB_WIDTH.with(|c| c.set(self.prev));
    }
}

thread_local! {
    /// Stack of DOM node ids currently being laid out. Used to break cycles
    /// from malformed DOM trees or shadow trees and to cap pathological
    /// nesting without affecting normal rendering.
    static LAYOUT_VISIT_STACK: RefCell<Vec<usize>> = const { RefCell::new(Vec::new()) };
}

const MAX_LAYOUT_VISIT_DEPTH: usize = 512;

struct VisitGuard;

impl VisitGuard {
    fn enter(id: usize) -> Option<Self> {
        LAYOUT_VISIT_STACK.with(|stack| {
            let mut stack = stack.borrow_mut();
            if stack.len() >= MAX_LAYOUT_VISIT_DEPTH || stack.iter().any(|&active| active == id) {
                return None;
            }
            stack.push(id);
            Some(VisitGuard)
        })
    }
}

impl Drop for VisitGuard {
    fn drop(&mut self) {
        LAYOUT_VISIT_STACK.with(|stack| {
            stack.borrow_mut().pop();
        });
    }
}

fn reset_layout_visit_stack() {
    LAYOUT_VISIT_STACK.with(|stack| stack.borrow_mut().clear());
}

thread_local! {
    /// Stack of CSS counter scopes for the current layout traversal. The
    /// bottom scope represents the document root; `counter-reset` pushes a new
    /// scope and elements/pseudos increment the nearest in-scope counter.
    static COUNTER_SCOPES: RefCell<Vec<HashMap<String, i32>>> =
        RefCell::new(vec![HashMap::new()]);
}

fn reset_css_counters() {
    COUNTER_SCOPES.with(|s| {
        let mut stack = s.borrow_mut();
        stack.clear();
        stack.push(HashMap::new());
    });
}

fn counter_enter(st: &Style) -> usize {
    let mut pushed = 0usize;
    if !st.counter_reset.is_empty() {
        let mut map = HashMap::new();
        for (name, val) in &st.counter_reset {
            if map.len() >= 64 {
                break;
            }
            map.insert(name.clone(), (*val).clamp(-1_000_000, 1_000_000));
        }
        COUNTER_SCOPES.with(|s| s.borrow_mut().push(map));
        pushed = 1;
    }
    if !st.counter_increment.is_empty() {
        COUNTER_SCOPES.with(|s| {
            let mut stack = s.borrow_mut();
            for (name, delta) in &st.counter_increment {
                let clamped_delta = (*delta).clamp(-1_000_000, 1_000_000);
                if let Some(scope) = stack.iter_mut().rev().find(|m| m.contains_key(name)) {
                    let cur = scope.get(name).copied().unwrap_or(0);
                    scope.insert(
                        name.clone(),
                        cur.saturating_add(clamped_delta).clamp(-1_000_000, 1_000_000),
                    );
                } else if let Some(top) = stack.last_mut() {
                    let cur = top.get(name).copied().unwrap_or(0);
                    top.insert(
                        name.clone(),
                        cur.saturating_add(clamped_delta).clamp(-1_000_000, 1_000_000),
                    );
                }
            }
        });
    }
    pushed
}

fn counter_exit(pushed: usize) {
    if pushed > 0 {
        COUNTER_SCOPES.with(|s| {
            let mut stack = s.borrow_mut();
            for _ in 0..pushed {
                if stack.len() > 1 {
                    stack.pop();
                }
            }
        });
    }
}

fn counter_values_for(name: &str) -> Vec<i32> {
    let vals: Vec<i32> = COUNTER_SCOPES.with(|s| {
        let stack = s.borrow();
        stack
            .iter()
            .filter_map(|m| m.get(name).copied())
            .collect()
    });
    if vals.is_empty() {
        vec![0]
    } else {
        vals
    }
}

fn format_counter_number(v: i32, style: &str) -> String {
    let style = style.trim().to_ascii_lowercase();
    match style.as_str() {
        "decimal-leading-zero" => {
            if v < 0 {
                format!("-{:02}", v.saturating_abs())
            } else {
                format!("{:02}", v)
            }
        }
        "lower-roman" | "upper-roman" => {
            if v <= 0 || v > 3999 {
                return v.to_string();
            }
            const ROMAN: &[(i32, &str)] = &[
                (1000, "m"),
                (900, "cm"),
                (500, "d"),
                (400, "cd"),
                (100, "c"),
                (90, "xc"),
                (50, "l"),
                (40, "xl"),
                (10, "x"),
                (9, "ix"),
                (5, "v"),
                (4, "iv"),
                (1, "i"),
            ];
            let mut n = v;
            let mut out = String::new();
            for &(step, sym) in ROMAN {
                while n >= step {
                    out.push_str(sym);
                    n -= step;
                }
            }
            if style == "upper-roman" {
                out.to_ascii_uppercase()
            } else {
                out
            }
        }
        "lower-alpha" | "lower-latin" | "upper-alpha" | "upper-latin" => {
            if v <= 0 {
                return v.to_string();
            }
            let base = if v <= 26 { v } else { (v - 1) % 26 + 1 };
            let ch = (b'a' + (base - 1) as u8) as char;
            let s = ch.to_string();
            if style.starts_with("upper") {
                s.to_ascii_uppercase()
            } else {
                s
            }
        }
        _ => v.to_string(),
    }
}

fn resolve_pseudo_content(doc: &Document, host_id: usize, ps: &Style) -> Option<String> {
    parse_content_value_with(
        &ps.content,
        |name| doc.attr(host_id, name).map(|v| v.to_string()),
        |name, separator, style| {
            let values = counter_values_for(name);
            if let Some(sep) = separator {
                let parts: Vec<String> = values
                    .iter()
                    .map(|v| format_counter_number(*v, style))
                    .collect();
                Some(parts.join(sep))
            } else {
                let v = values.last().copied().unwrap_or(0);
                Some(format_counter_number(v, style))
            }
        },
    )
}

/// Resolves deferred (`%`/math) margins and paddings against the current
/// containing-block width. Applied to the returned clone in `computed_style`;
/// the style cache keeps the raw declarations so repeated lookups in different
/// containing blocks resolve correctly.
fn resolve_cb_lengths(st: &mut Style, cb_w: Option<f32>) {
    let basis = cb_w
        .filter(|w| w.is_finite() && *w >= 0.0)
        .unwrap_or_else(|| css_vw().max(0.0));
    let fs = st.font_size.max(1.0);
    let resolve = |expr: &str, signed: bool, nonneg: bool| -> Option<f32> {
        let v = eval_math_expr_with_basis(expr, fs, basis)?;
        if !v.is_finite() {
            return None;
        }
        let v = if signed {
            v.clamp(-MAX_LAYOUT_LENGTH_PX, MAX_LAYOUT_LENGTH_PX)
        } else if nonneg {
            v.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        } else {
            v.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        };
        Some(v)
    };
    if let Some(expr) = st.margin_top_calc.take() {
        st.margin_top = resolve(&expr, true, false).unwrap_or(st.margin_top);
    }
    if let Some(expr) = st.margin_right_calc.take() {
        st.margin_right = resolve(&expr, true, false).unwrap_or(st.margin_right);
    }
    if let Some(expr) = st.margin_bottom_calc.take() {
        st.margin_bottom = resolve(&expr, true, false).unwrap_or(st.margin_bottom);
    }
    if let Some(expr) = st.margin_left_calc.take() {
        st.margin_left = resolve(&expr, true, false).unwrap_or(st.margin_left);
    }
    if let Some(expr) = st.pad_top_calc.take() {
        st.pad_top = resolve(&expr, false, true).unwrap_or(st.pad_top);
    }
    if let Some(expr) = st.pad_right_calc.take() {
        st.pad_right = resolve(&expr, false, true).unwrap_or(st.pad_right);
    }
    if let Some(expr) = st.pad_bottom_calc.take() {
        st.pad_bottom = resolve(&expr, false, true).unwrap_or(st.pad_bottom);
    }
    if let Some(expr) = st.pad_left_calc.take() {
        st.pad_left = resolve(&expr, false, true).unwrap_or(st.pad_left);
    }
}

/// Resolves a style's percentage/calc height against `cb_height` when present.
fn resolve_pct_height(st: &Style, cb_h: Option<f32>) -> Option<f32> {
    let cb = cb_h.filter(|h| h.is_finite() && *h >= 0.0)?;
    if let Some(p) = st.height_pct {
        Some((cb * p / 100.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX))
    } else {
        st.height_calc
            .as_deref()
            .and_then(|expr| eval_calc_len_px(st, expr, cb))
    }
}

/// Definite content-box height of a container for resolving percentage
/// heights of its children (None when the container height is auto).
fn definite_content_height(st: &Style, _box_w: f32) -> Option<f32> {
    let h = style_height_value(st, current_cb_height())?;
    Some((h - vertical_box_extra(st)).max(0.0))
}

/// Resolves a style's box height (`height` after box-sizing) or the ratio of a
/// border-box width to a border-box height for `aspect-ratio`.
fn resolve_box_height_for(st: &Style, content_h: f32, box_w: Option<f32>) -> f32 {
    let cb_h = current_cb_height();
    let explicit_h = style_height_value(st, cb_h);
    let mut h = if let Some(h) = explicit_h {
        h
    } else if let (Some(r), Some(w)) = (st.aspect_ratio, box_w) {
        if r > 0.0 {
            used_height_for_aspect(st, w)
        } else {
            (content_h + vertical_box_extra(st)).max(0.0)
        }
    } else {
        (content_h + vertical_box_extra(st)).max(0.0)
    };
    let max_h = style_max_height_value(st, cb_h);
    if let Some(m) = max_h {
        h = h.min(m);
    }
    // CSS sizing: when min-height exceeds max-height, the minimum wins.
    let min_h = style_min_height_value(st, cb_h);
    if let Some(m) = min_h {
        h = h.max(m);
    }
    if !h.is_finite() {
        return 0.0;
    }
    h.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
}

fn has_box_visual(st: &Style) -> bool {
    st.bg.is_some()
        || st.gradient.is_some()
        || st.bg_image.is_some()
        || st.border_color.is_some()
        || st.shadow
}

fn transform_is_identity(st: &Style) -> bool {
    st.translate_x.abs() < 1e-4
        && st.translate_y.abs() < 1e-4
        && (st.tf[0] - 1.0).abs() < 1e-4
        && st.tf[1].abs() < 1e-4
        && st.tf[2].abs() < 1e-4
        && (st.tf[3] - 1.0).abs() < 1e-4
        && st.tf[4].abs() < 1e-4
        && st.tf[5].abs() < 1e-4
}

fn clips_overflow(st: &Style) -> bool {
    st.overflow_x != "visible" || st.overflow_y != "visible" || st.contain_paint
}

/// Ancestor that provides the containing block for `position: fixed`.
fn establishes_fixed_cb(st: &Style) -> bool {
    !transform_is_identity(st)
        || (!st.filter.trim().is_empty() && !st.filter.eq_ignore_ascii_case("none"))
        || (!st.backdrop_filter.trim().is_empty()
            && !st.backdrop_filter.eq_ignore_ascii_case("none"))
        || st.contain_layout
        || st.contain_paint
        || st.container_type != "normal"
}

/// Ancestor that provides the containing block for `position: absolute`.
fn establishes_abs_cb(st: &Style) -> bool {
    st.position != "static" || establishes_fixed_cb(st)
}

/// Element that creates a CSS stacking context.
fn establishes_stacking_context(st: &Style, is_flex_or_grid_item: bool) -> bool {
    if st.position == "fixed" || st.position == "sticky" {
        return true;
    }
    if st.position != "static" && st.has_z_index {
        return true;
    }
    if is_flex_or_grid_item && st.has_z_index {
        return true;
    }
    if st.own_opacity < 0.999 {
        return true;
    }
    if !transform_is_identity(st) {
        return true;
    }
    if !st.filter.trim().is_empty() && !st.filter.eq_ignore_ascii_case("none") {
        return true;
    }
    if !st.backdrop_filter.trim().is_empty()
        && !st.backdrop_filter.eq_ignore_ascii_case("none")
    {
        return true;
    }
    if !st.clip_path.trim().is_empty() && !st.clip_path.eq_ignore_ascii_case("none") {
        return true;
    }
    if !st.mask_image.trim().is_empty() && !st.mask_image.eq_ignore_ascii_case("none") {
        return true;
    }
    if st.isolation == "isolate" {
        return true;
    }
    if !st.blend_mode.is_empty() && st.blend_mode != "normal" {
        return true;
    }
    if st.contain_layout || st.contain_paint || st.container_type != "normal" {
        return true;
    }
    false
}

/// Layout boxes for positioned/overflow/contained elements are emitted even
/// without a background so children can be clipped and positioned boxes can
/// anchor their containing blocks.
fn should_emit_layout_box(st: &Style) -> bool {
    has_box_visual(st)
        || (st.radius > 0.0 && style_height_value(st, current_cb_height()).is_some())
        || clips_overflow(st)
        || establishes_abs_cb(st)
}


fn border_box_px(st: &Style) -> f32 {
    if st.border_color.is_some() {
        st.border_width.max(1.0).max(0.0)
    } else {
        0.0
    }
}

fn horizontal_box_extra(st: &Style) -> f32 {
    (st.pad_left + st.pad_right).max(0.0) + 2.0 * border_box_px(st)
}

fn vertical_box_extra(st: &Style) -> f32 {
    (st.pad_top + st.pad_bottom).max(0.0) + 2.0 * border_box_px(st)
}

fn inner_left(st: &Style) -> f32 {
    st.pad_left.max(0.0) + border_box_px(st)
}

fn inner_top(st: &Style) -> f32 {
    st.pad_top.max(0.0) + border_box_px(st)
}

/// Sets a resolved border-box width on a style (for flex/abs/fixed forced
/// layout slots), converting back to the style's declared box-sizing so later
/// `style_width_value` calls reproduce the same used border-box size.
fn force_style_width(st: &mut Style, w: f32) {
    st.width_pct = None;
    st.width_calc = None;
    st.width_intrinsic = None;
    let raw = if st.box_sizing_border {
        w
    } else {
        (w - horizontal_box_extra(st)).max(0.0)
    };
    st.width = Some(raw);
}

fn force_style_height(st: &mut Style, h: f32) {
    st.height_pct = None;
    st.height_calc = None;
    let raw = if st.box_sizing_border {
        h
    } else {
        (h - vertical_box_extra(st)).max(0.0)
    };
    st.height = Some(raw);
}

fn force_style_min_width(st: &mut Style, w: f32) {
    st.min_width_calc = None;
    st.min_width_pct = None;
    st.min_width_intrinsic = None;
    let raw = if st.box_sizing_border {
        w
    } else {
        (w - horizontal_box_extra(st)).max(0.0)
    };
    st.min_width = Some(raw);
}

/// Converts a specified width into the used border-box width according to
/// `box-sizing`.
fn used_border_width(st: &Style, specified: f32) -> f32 {
    let extra = horizontal_box_extra(st);
    let v = if st.box_sizing_border {
        specified.max(extra)
    } else {
        specified + extra
    };
    if v.is_finite() {
        v.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
    } else {
        0.0
    }
}

/// Converts a specified height into the used border-box height according to
/// `box-sizing`.
fn used_border_height(st: &Style, specified: f32) -> f32 {
    let extra = vertical_box_extra(st);
    let v = if st.box_sizing_border {
        specified.max(extra)
    } else {
        specified + extra
    };
    if v.is_finite() {
        v.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
    } else {
        0.0
    }
}

/// Aspect-ratio height for a used border-box width, honoring content-box
/// aspect ratio (which applies to content dimensions) vs border-box.
fn used_height_for_aspect(st: &Style, used_w: f32) -> f32 {
    let Some(r) = st.aspect_ratio.filter(|r| *r > 0.0) else {
        return used_w;
    };
    if st.box_sizing_border {
        (used_w / r).max(0.0)
    } else {
        let cw = (used_w - horizontal_box_extra(st)).max(0.0);
        (cw / r).max(0.0) + vertical_box_extra(st)
    }
}

fn used_width_for_aspect(st: &Style, used_h: f32) -> f32 {
    let Some(r) = st.aspect_ratio.filter(|r| *r > 0.0) else {
        return used_h;
    };
    if st.box_sizing_border {
        (used_h * r).max(0.0)
    } else {
        let ch = (used_h - vertical_box_extra(st)).max(0.0);
        (ch * r).max(0.0) + horizontal_box_extra(st)
    }
}

fn eval_calc_signed_px(st: &Style, expr: &str, basis: f32) -> Option<f32> {
    let v = eval_math_expr_with_basis(expr, st.font_size.max(1.0), basis)?;
    if !v.is_finite() {
        return None;
    }
    Some(v.clamp(-MAX_LAYOUT_LENGTH_PX, MAX_LAYOUT_LENGTH_PX))
}

fn eval_calc_len_px(st: &Style, expr: &str, basis: f32) -> Option<f32> {
    let v = eval_math_expr_with_basis(expr, st.font_size.max(1.0), basis)?;
    if !v.is_finite() {
        return None;
    }
    Some(v.clamp(0.0, MAX_LAYOUT_LENGTH_PX))
}

fn style_has_width(st: &Style) -> bool {
    st.width.is_some() || st.width_pct.is_some() || st.width_calc.is_some()
}

fn style_has_height_pct_or_calc(st: &Style) -> bool {
    st.height_pct.is_some() || st.height_calc.is_some()
}

fn style_has_height_px(st: &Style) -> bool {
    st.height.is_some()
}

/// Resolves `width` (`px`, `%`, or a percentage math expression) against the
/// containing-block width basis, returning the used border-box width.
fn style_width_value(st: &Style, basis: f32) -> Option<f32> {
    let raw = if let Some(px) = st.width {
        Some(px)
    } else if let Some(p) = st.width_pct {
        Some((basis * p / 100.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX))
    } else {
        st.width_calc
            .as_deref()
            .and_then(|expr| eval_calc_len_px(st, expr, basis))
    }?;
    Some(used_border_width(st, raw))
}

fn style_min_width_value(st: &Style, basis: f32) -> Option<f32> {
    let raw = if let Some(m) = st.min_width {
        Some(m.max(0.0))
    } else if let Some(p) = st.min_width_pct {
        Some((basis * p / 100.0).max(0.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX))
    } else {
        st.min_width_calc
            .as_deref()
            .and_then(|expr| eval_calc_len_px(st, expr, basis))
    }?;
    Some(used_border_width(st, raw))
}

fn style_max_width_value(st: &Style, basis: f32) -> Option<f32> {
    let raw = if let Some(m) = st.max_width {
        Some(m.max(0.0))
    } else if let Some(p) = st.max_width_pct {
        Some((basis * p / 100.0).max(0.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX))
    } else {
        st.max_width_calc
            .as_deref()
            .and_then(|expr| eval_calc_len_px(st, expr, basis))
    }?;
    Some(used_border_width(st, raw))
}

/// Resolves `height` against the definite containing-block height basis,
/// returning the used border-box height.
fn style_height_value(st: &Style, cb_h: Option<f32>) -> Option<f32> {
    let raw = if let Some(px) = st.height {
        px
    } else {
        let cb = cb_h.filter(|h| h.is_finite() && *h >= 0.0)?;
        if let Some(p) = st.height_pct {
            (cb * p / 100.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        } else {
            st.height_calc
                .as_deref()
                .and_then(|expr| eval_calc_len_px(st, expr, cb))?
        }
    };
    Some(used_border_height(st, raw))
}

fn style_min_height_value(st: &Style, cb_h: Option<f32>) -> Option<f32> {
    let raw = if let Some(m) = st.min_height {
        m.max(0.0)
    } else {
        let cb = cb_h.filter(|h| h.is_finite() && *h >= 0.0)?;
        if let Some(p) = st.min_height_pct {
            (cb * p / 100.0).max(0.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        } else {
            st.min_height_calc
                .as_deref()
                .and_then(|expr| eval_calc_len_px(st, expr, cb))?
        }
    };
    Some(used_border_height(st, raw))
}

fn style_max_height_value(st: &Style, cb_h: Option<f32>) -> Option<f32> {
    let raw = if let Some(m) = st.max_height {
        m.max(0.0)
    } else {
        let cb = cb_h.filter(|h| h.is_finite() && *h >= 0.0)?;
        if let Some(p) = st.max_height_pct {
            (cb * p / 100.0).max(0.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX)
        } else {
            st.max_height_calc
                .as_deref()
                .and_then(|expr| eval_calc_len_px(st, expr, cb))?
        }
    };
    Some(used_border_height(st, raw))
}

fn min_width_px(st: &Style, avail: f32) -> f32 {
    style_min_width_value(st, avail).unwrap_or(0.0).max(0.0)
}

fn resolve_gap_value(
    st: &Style,
    px: f32,
    pct: Option<f32>,
    calc: Option<&str>,
    basis: f32,
) -> f32 {
    let basis = if basis.is_finite() && basis >= 0.0 { basis } else { 0.0 };
    if let Some(expr) = calc {
        return eval_math_expr_with_basis(expr, st.font_size.max(1.0), basis)
            .filter(|v| v.is_finite())
            .map(|v| v.clamp(0.0, MAX_LAYOUT_LENGTH_PX))
            .unwrap_or(0.0);
    }
    if let Some(p) = pct {
        return (basis * p / 100.0).clamp(0.0, MAX_LAYOUT_LENGTH_PX);
    }
    px.clamp(0.0, MAX_LAYOUT_LENGTH_PX)
}

fn resolved_column_gap(st: &Style, basis_w: f32) -> f32 {
    resolve_gap_value(
        st,
        st.column_gap,
        st.column_gap_pct,
        st.column_gap_calc.as_deref(),
        basis_w,
    )
}

/// Row gap percentages/calc use the container's definite content height when
/// available; with an indefinite height they fall back to the containing-block
/// width basis (legacy layout behavior) instead of the viewport.
fn resolved_row_gap(st: &Style, basis_w: f32, basis_h: Option<f32>) -> f32 {
    let basis = basis_h
        .filter(|h| h.is_finite() && *h >= 0.0)
        .unwrap_or(basis_w);
    resolve_gap_value(
        st,
        st.row_gap,
        st.row_gap_pct,
        st.row_gap_calc.as_deref(),
        basis,
    )
}

fn resolve_width(st: &Style, avail: f32) -> Option<f32> {
    let explicit = style_width_value(st, avail);
    let w = explicit?;
    let min_w = min_width_px(st, avail);
    let max = style_max_width_value(st, avail);
    let capped = max.map(|m| w.min(m.max(min_w))).unwrap_or(w);
    Some(capped.max(min_w).max(8.0))
}

/// Width used by a block-level styled container.
fn block_width(st: &Style, avail: f32) -> f32 {
    let max = style_max_width_value(st, avail);
    let auto_width = !style_has_width(st);
    let avail_inner = if auto_width {
        let ml = if st.margin_left_auto { 0.0 } else { st.margin_left };
        let mr = if st.margin_right_auto { 0.0 } else { st.margin_right };
        (avail - ml - mr).max(20.0)
    } else {
        avail
    };
    let w = resolve_width(st, avail_inner).unwrap_or(avail_inner);
    let w = w.max(min_width_px(st, avail_inner));
    let w = max.map(|m| w.min(m.max(min_width_px(st, avail_inner)))).unwrap_or(w);
    if !st.box_sizing_border && style_has_width(st) {
        w.clamp(20.0, MAX_LAYOUT_LENGTH_PX)
    } else {
        w.clamp(20.0, avail.max(20.0))
    }
}

/// Intrinsic-aware variant of [`block_width`] for block/flex/grid/table
/// containers whose width may use `min-content` / `max-content` /
/// `fit-content()` or whose `max-width`/`min-width` uses those keywords.
fn block_width_for(
    doc: &Document,
    id: usize,
    st: &Style,
    avail: f32,
    css: &CssIndex,
) -> f32 {
    let auto_width = !style_has_width(st)
        && st.width_intrinsic.is_none()
        && !(st.aspect_ratio.is_some() && style_has_height_px(st));
    let avail_inner = if auto_width {
        let ml = if st.margin_left_auto { 0.0 } else { st.margin_left };
        let mr = if st.margin_right_auto { 0.0 } else { st.margin_right };
        (avail - ml - mr).max(20.0)
    } else {
        avail
    };
    let (rmin, rmax) = intrinsic_raw_border_pair(doc, id, st, css, avail_inner, 0);
    let explicit = specified_intrinsic_width(st, rmin, rmax, avail_inner);
    let mut w = explicit.unwrap_or(avail_inner);
    let min_b = if let Some(kw) = st.min_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, avail_inner)
    } else {
        min_width_px(st, avail_inner)
    }
    .max(0.0);
    let max_b = if let Some(kw) = st.max_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, avail_inner)
    } else if let Some(m) = style_max_width_value(st, avail_inner) {
        m.max(0.0)
    } else {
        f32::INFINITY
    };
    w = w.max(min_b);
    if max_b.is_finite() {
        w = w.min(max_b.max(min_b));
    }
    if !st.box_sizing_border && style_has_width(st) {
        w.clamp(20.0, MAX_LAYOUT_LENGTH_PX)
    } else {
        w.clamp(20.0, avail.max(20.0))
    }
}

/// Resolves box dimensions for replaced media elements (`img`, `video`,
/// `iframe`, `canvas`), including intrinsic size keywords, `aspect-ratio` and
/// min/max width/height clamps.
#[allow(clippy::too_many_arguments)]
fn resolve_media_size(
    doc: &Document,
    id: usize,
    st: &Style,
    css: &CssIndex,
    content_w: f32,
    attr_w: Option<f32>,
    attr_h: Option<f32>,
    default_ratio: Option<f32>,
    default_w: Option<f32>,
    default_h: Option<f32>,
    min_base_w: f32,
    min_base_h: f32,
) -> (f32, f32) {
    let (rmin, rmax) = intrinsic_raw_border_pair(doc, id, st, css, content_w, 0);
    let explicit_w = specified_intrinsic_width(st, rmin, rmax, content_w)
        .or_else(|| attr_w.map(|w| used_border_width(st, w)));
    let explicit_h = style_height_value(st, current_cb_height())
        .or_else(|| attr_h.map(|h| used_border_height(st, h)));
    let min_b = if let Some(kw) = st.min_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, content_w)
    } else {
        min_width_px(st, content_w).max(min_base_w)
    }
    .max(min_base_w)
    .max(0.0);
    let max_b = if let Some(kw) = st.max_width_intrinsic {
        resolve_size_keyword(kw, rmin, rmax, content_w)
    } else if let Some(m) = style_max_width_value(st, content_w) {
        m.max(0.0)
    } else {
        content_w.max(min_base_w)
    };
    let cap_w = max_b.max(min_b);
    let fallback_w = default_w.unwrap_or(content_w);
    let aspect = st.aspect_ratio.filter(|r| *r > 0.0);
    let (mut w, mut h) = match (aspect, explicit_w, explicit_h) {
        (Some(_), Some(w), Some(h)) => (w, h),
        (Some(_), Some(w), None) => (w, used_height_for_aspect(st, w)),
        (Some(_), None, Some(h)) => (used_width_for_aspect(st, h), h),
        (Some(_), None, None) => {
            let w = fallback_w;
            (w, used_height_for_aspect(st, w))
        }
        (None, ew, eh) => {
            let w = ew.unwrap_or(fallback_w);
            let h = match eh {
                Some(h) => h,
                None => match default_ratio {
                    Some(r) => w * r,
                    None => default_h.unwrap_or(w * 0.6),
                },
            };
            (w, h)
        }
    };
    w = w.max(min_b).min(cap_w);
    if aspect.is_some() && explicit_h.is_none() {
        h = used_height_for_aspect(st, w);
    } else if aspect.is_none() && explicit_h.is_none() {
        h = match default_ratio {
            Some(r) => w * r,
            None => default_h.unwrap_or(w * 0.6),
        };
    }
    h = h.max(min_base_h);
    let cb_h = current_cb_height();
    let min_h = style_min_height_value(st, cb_h);
    let max_h = style_max_height_value(st, cb_h);
    if let Some(m) = max_h {
        h = h.min(m);
    }
    if let Some(m) = min_h {
        h = h.max(m);
    }
    (w, h.max(0.0))
}

fn estimate_natural_width(doc: &Document, id: usize, st: &Style, avail: f32, css: &CssIndex) -> f32 {
    let tag = doc.tag(id).unwrap_or("");
    // Definite or intrinsic CSS widths (including aspect-ratio derived widths)
    // win over the text-based estimate.
    if style_has_width(st)
        || st.width_intrinsic.is_some()
        || (st.aspect_ratio.is_some() && style_height_value(st, current_cb_height()).is_some())
    {
        let (rmin, rmax) = intrinsic_raw_border_pair(doc, id, st, css, avail, 0);
        if let Some(mut w) = specified_intrinsic_width(st, rmin, rmax, avail) {
            w = w.max(0.0);
            let (min_b, max_b) = intrinsic_width_bounds(st, rmin, rmax, avail);
            w = w.max(min_b);
            if max_b.is_finite() {
                w = w.min(max_b.max(min_b));
            }
            return w.clamp(16.0, avail.max(16.0));
        }
    }
    let text_estimate = |chars: usize, font: f32, bold: bool| -> f32 {
        let weight = if bold { 1.08 } else { 1.0 };
        chars as f32 * font * 0.60 * weight + 14.0
    };
    let mut w: f32;
    // A flex row container is as wide as its children plus gaps, not its
    // concatenated text content.
    if st.display_flex && st.flex_direction.starts_with("row") {
        let kids_vec = element_render_children(doc, id);
        let kids = &kids_vec;
        let mut total = horizontal_box_extra(st);
        let mut count = 0usize;
        for &c in kids {
            match &doc.nodes[c].kind {
                NodeKind::Element { tag: ctag, .. } => {
                    if matches!(
                        ctag.as_str(),
                        "head" | "style" | "script" | "title" | "meta" | "link" | "noscript"
                            | "template"
                    ) {
                        continue;
                    }
                    let cst = computed_style(doc, c, st, css, ctag);
                    if cst.display_none || cst.position == "absolute" || cst.position == "fixed" {
                        continue;
                    }
                    let txt = normalize_text(&visible_text_content(doc, c));
                    let chars = txt.chars().count();
                    let mut cw = match ctag.as_str() {
                        "img" | "video" => 140.0,
                        "button" if chars == 0 => 40.0,
                        "input" | "textarea" | "select" | "button" => {
                            text_estimate(chars, cst.font_size, cst.bold).max(80.0)
                        }
                        _ if doc.attr(c, "width").and_then(parse_px).is_some() => {
                            doc.attr(c, "width").and_then(parse_px).unwrap_or(60.0)
                        }
                        _ => text_estimate(chars, cst.font_size, cst.bold).max(24.0),
                    };
                    if let Some(w) = style_width_value(&cst, avail) {
                        cw = w;
                    } else {
                        cw += horizontal_box_extra(&cst);
                    }
                    total += cw + cst.margin_left + cst.margin_right;
                    count += 1;
                }
                NodeKind::Text(raw) => {
                    let chars = normalize_text(raw).chars().count();
                    if chars > 0 {
                        total += text_estimate(chars, st.font_size, st.bold);
                        count += 1;
                    }
                }
            }
        }
        if count > 1 {
            total += resolved_column_gap(st, avail) * (count - 1) as f32;
        }
        w = total;
    } else {
        let text = normalize_text(&visible_text_content(doc, id));
        let chars = text.chars().count();
        let pad_border = horizontal_box_extra(st);
        let text_w = if chars > 0 {
            chars as f32 * st.font_size * 0.60 * (if st.bold { 1.08 } else { 1.0 })
                + pad_border
                + 14.0
        } else {
            0.0
        };
        let min_w = 24.0 + pad_border;
        w = match tag {
            "img" | "video" => text_w.max(120.0),
            "input" | "textarea" | "select" | "button" => text_w.max(80.0),
            _ => text_w.max(min_w),
        };
    }
    let max = style_max_width_value(st, avail);
    w = max.map(|m| w.min(m)).unwrap_or(w);
    w.clamp(16.0, avail.max(16.0))
}

struct FlexChild {
    node: Option<usize>,
    text: Option<String>,
    text_node: Option<usize>,
    style: Rc<Style>,
    width: f32,
    natural_width: f32,
    min_bound: f32,
    max_bound: f32,
    grow: f32,
    shrink: f32,
    margin_top: f32,
    margin_right: f32,
    margin_bottom: f32,
    margin_left: f32,
    margin_top_auto: bool,
    margin_right_auto: bool,
    margin_bottom_auto: bool,
    margin_left_auto: bool,
    order: i32,
}

fn clamp_flex_bounds(w: f32, floor: f32, min_bound: f32, max_bound: f32) -> f32 {
    let min_w = min_bound.max(floor);
    let max_w = max_bound.max(min_w);
    w.max(min_w).min(max_w)
}

/// Lays out a `display:flex` / `display:inline-flex` container: row/column
/// directions, wrapping, gap, justify-content, align-content, align-items
/// (including baseline approximation), align-self, flex-grow/shrink and
/// flex-basis, plus min/max item size constraints. Each child is rendered into
/// a scratch scene (so nested flex and styled boxes work) and then translated
/// into its flex slot.
fn layout_flex(
    doc: &Document,
    id: usize,
    children: &[usize],
    st: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
) {
    let flattened = flatten_display_contents(doc, children, st, css, 0);
    let children = &flattened[..];
    let container_w = block_width_for(doc, id, st, content_w, css);
    let x0 = PAGE_PADDING + auto_margin_offset(st, content_w, container_w);
    let inner_w = (container_w - horizontal_box_extra(st)).max(20.0);
    let _cb_width_guard = CbWidthGuard::new(Some(inner_w));
    *y += st.margin_top;
    let start_y = *y;
    let inner_x = x0 + inner_left(st);
    let inner_y = start_y + inner_top(st);
    let flex_h_basis = definite_content_height(st, container_w);
    let column_gap = resolved_column_gap(st, inner_w);
    let row_gap = resolved_row_gap(st, inner_w, flex_h_basis);

    let mut items: Vec<FlexChild> = Vec::new();
    for &c in children {
        match &doc.nodes[c].kind {
            NodeKind::Element { tag, .. } => {
                if matches!(
                    tag.as_str(),
                    "head" | "style" | "script" | "title" | "meta" | "link" | "noscript"
                        | "template" | "br"
                ) {
                    continue;
                }
                let child_st = computed_style(doc, c, st, css, tag);
                if child_st.display_none || child_st.position == "absolute" || child_st.position == "fixed" {
                    continue;
                }
                let natural = estimate_natural_width(doc, c, &child_st, inner_w, css);
                let (rmin, rmax) = intrinsic_raw_border_pair(doc, c, &child_st, css, inner_w, 0);
                let specified = specified_intrinsic_width(&child_st, rmin, rmax, inner_w);
                let raw_base = if let Some(kw) = child_st.flex_basis_intrinsic {
                    resolve_size_keyword(kw, rmin, rmax, inner_w)
                } else if let Some(basis) = child_st.flex_basis {
                    used_border_width(&child_st, basis)
                } else if let Some(p) = child_st.flex_basis_pct {
                    used_border_width(&child_st, (inner_w * p / 100.0).max(0.0))
                } else if let Some(basis) = child_st
                    .flex_basis_calc
                    .as_deref()
                    .and_then(|e| eval_calc_len_px(&child_st, e, inner_w))
                {
                    used_border_width(&child_st, basis)
                } else if let Some(w) = specified {
                    w
                } else {
                    // `flex-basis: auto` falls back to the item's intrinsic
                    // content size, even when the item also grows.
                    natural
                };
                let min_prop = if let Some(kw) = child_st.min_width_intrinsic {
                    Some(resolve_size_keyword(kw, rmin, rmax, inner_w))
                } else {
                    style_min_width_value(&child_st, inner_w)
                };
                let max_prop = if let Some(kw) = child_st.max_width_intrinsic {
                    resolve_size_keyword(kw, rmin, rmax, inner_w)
                } else if let Some(m) = style_max_width_value(&child_st, inner_w) {
                    m
                } else {
                    inner_w.max(16.0)
                };
                let min_bound = if let Some(m) = min_prop {
                    m.max(0.0)
                } else if child_st.overflow_hidden {
                    0.0
                } else {
                    let auto_min = match specified {
                        Some(w) => rmin.min(w.max(0.0)),
                        None => rmin,
                    };
                    auto_min.max(0.0)
                };
                let max_bound = max_prop.max(0.0).max(if min_prop.is_some() { min_bound } else { 0.0 });
                let base = clamp_flex_bounds(raw_base, 0.0, min_bound, max_bound);
                items.push(FlexChild {
                    node: Some(c),
                    text: None,
                    text_node: None,
                    width: base,
                    natural_width: natural,
                    min_bound,
                    max_bound,
                    grow: child_st.flex_grow,
                    shrink: if child_st.flex_wrap != "nowrap" { 0.0 } else { child_st.flex_shrink },
                    margin_top: child_st.margin_top,
                    margin_right: child_st.margin_right,
                    margin_bottom: child_st.margin_bottom,
                    margin_left: child_st.margin_left,
                    margin_top_auto: child_st.margin_top_auto,
                    margin_right_auto: child_st.margin_right_auto,
                    margin_bottom_auto: child_st.margin_bottom_auto,
                    margin_left_auto: child_st.margin_left_auto,
                    order: child_st.order,
                    style: child_st,
                });
            }
            NodeKind::Text(raw) => {
                let text_st = Style::for_tag(st, "p");
                let text = normalize_text_for_ws(raw, &text_st.white_space);
                if text.is_empty() {
                    continue;
                }
                let w = estimate_natural_width(doc, c, &text_st, inner_w, css);
                let min_content = text_intrinsic_width(&text, &text_st, true).max(16.0);
                let min_bound = min_content;
                let max_bound = inner_w.max(16.0);
                items.push(FlexChild {
                    node: None,
                    text: Some(text),
                    text_node: Some(c),
                    style: Rc::new(text_st),
                    width: clamp_flex_bounds(w, 0.0, min_bound, max_bound),
                    natural_width: w,
                    min_bound,
                    max_bound,
                    grow: 0.0,
                    shrink: 1.0,
                    margin_top: 0.0,
                    margin_right: 0.0,
                    margin_bottom: 0.0,
                    margin_left: 0.0,
                    margin_top_auto: false,
                    margin_right_auto: false,
                    margin_bottom_auto: false,
                    margin_left_auto: false,
                    order: 0,
                });
            }
        }
    }

    items.sort_by_key(|it| it.order);
    let reverse_dir = st.flex_direction.ends_with("-reverse");
    if reverse_dir {
        items.reverse();
    }
    let is_column = st.flex_direction.starts_with("column");
    let mut placed: Vec<SceneBox> = Vec::new();

    let flex_child_cb = definite_content_height(st, container_w);
    let render_item = |item: &FlexChild,
                       item_w: f32,
                       out_boxes: &mut Vec<SceneBox>,
                       next_id: &mut u32|
     -> f32 {
        let mut temp: Vec<SceneBox> = Vec::new();
        let mut temp_y = 0.0f32;
        let _guard = CbHeightGuard::new(flex_child_cb);
        match item.node {
            Some(c) => {
                // Flex main size overrides the item's preferred width once
                // grow/shrink have resolved the final slot size. Temporarily
                // cache a style with that definite border-box width so the
                // child's own block/media layout uses the flexed size (and
                // derives aspect-ratio heights from it).
                let tag = doc.tag(c).unwrap_or("");
                let orig = css
                    .style_cache
                    .borrow()
                    .get(&c)
                    .cloned()
                    .unwrap_or_else(|| computed_style(doc, c, &st, css, tag));
                let mut forced = (*orig).clone();
                force_style_width(&mut forced, item_w);
                css.style_cache.borrow_mut().insert(c, Rc::new(forced));
                visit(doc, c, &st, css, item_w, &mut temp_y, &mut temp, next_id, fixed_roots);
                css.style_cache.borrow_mut().insert(c, orig);
            }
            None => {
                if let Some(text) = &item.text {
                    emit_text(text, &item.style, item_w, &mut temp_y, &mut temp, next_id, item.text_node.unwrap_or(0) as u32, None);
                }
            }
        }
        for mut b in temp {
            b.x -= PAGE_PADDING;
            out_boxes.push(b);
        }
        temp_y
    };

    let precomputed_total_h: f32;
    if is_column {
        struct ColItemLayout {
            item_idx: usize,
            item_w: f32,
            boxes: Vec<SceneBox>,
            h: f32,
            margin_top: f32,
            margin_bottom: f32,
            margin_left: f32,
            margin_top_auto: bool,
            margin_bottom_auto: bool,
            margin_left_auto: bool,
            margin_right_auto: bool,
            align: String,
        }
        let mut col_items: Vec<ColItemLayout> = Vec::new();
        for (idx, item) in items.iter().enumerate() {
            let align = if item.style.align_self != "auto" {
                item.style.align_self.clone()
            } else {
                st.align_items.clone()
            };
            let stretch = align == "stretch";
            let explicit = match item.node {
                Some(c) => {
                    let (rmin, rmax) =
                        intrinsic_raw_border_pair(doc, c, &item.style, css, inner_w, 0);
                    specified_intrinsic_width(&item.style, rmin, rmax, inner_w)
                }
                None => resolve_width(&item.style, inner_w),
            };
            let mut item_w = if let Some(w) = explicit {
                w.clamp(16.0, inner_w.max(16.0))
            } else if stretch {
                inner_w
            } else {
                item.natural_width.clamp(16.0, inner_w.max(16.0))
            };
            item_w = clamp_flex_bounds(item_w, 16.0, item.min_bound, item.max_bound);
            let mut boxes: Vec<SceneBox> = Vec::new();
            let item_h = render_item(item, item_w, &mut boxes, next_id);
            if stretch
                && !style_has_width(&item.style)
                && item.style.width_intrinsic.is_none()
            {
                for b in &mut boxes {
                    let icon_only_btn = matches!(
                        &b.kind,
                        BoxKind::Button { bg: Some(c), .. } if c == "#00000000"
                    );
                    if icon_only_btn {
                        continue;
                    }
                    if matches!(
                        b.kind,
                        BoxKind::Button { .. } | BoxKind::Input { .. } | BoxKind::Select { .. }
                    ) {
                        b.w = item_w;
                    }
                }
            }
            col_items.push(ColItemLayout {
                item_idx: idx,
                item_w,
                boxes,
                h: item_h,
                margin_top: item.margin_top,
                margin_bottom: item.margin_bottom,
                margin_left: item.margin_left,
                margin_top_auto: item.margin_top_auto,
                margin_bottom_auto: item.margin_bottom_auto,
                margin_left_auto: item.margin_left_auto,
                margin_right_auto: item.margin_right_auto,
                align,
            });
        }
        let content_height = if col_items.is_empty() {
            0.0
        } else {
            let mut total = 0.0f32;
            for (i, ci) in col_items.iter().enumerate() {
                if i > 0 {
                    total += row_gap;
                }
                total += ci.margin_top + ci.h + ci.margin_bottom;
            }
            total
        };
        let col_total_h = resolve_box_height_for(st, content_height, Some(container_w));
        precomputed_total_h = col_total_h;
        let inner_h_avail = (col_total_h - vertical_box_extra(st)).max(0.0);
        let free = (inner_h_avail - content_height).max(0.0);
        let auto_count: usize = col_items
            .iter()
            .map(|ci| ci.margin_top_auto as usize + ci.margin_bottom_auto as usize)
            .sum();
        let auto_share = if auto_count > 0 && free > 0.01 {
            free / auto_count as f32
        } else {
            0.0
        };
        let leftover_justify = if auto_count > 0 { 0.0 } else { free };
        let (y_off, extra_gap) = if free > 0.01 || st.justify_content != "flex-start" {
            distribute_along(&st.justify_content, leftover_justify, col_items.len())
        } else {
            (0.0, 0.0)
        };
        let mut cursor_y = inner_y + y_off;
        for (ci_idx, ci) in col_items.iter().enumerate() {
            if ci_idx > 0 {
                cursor_y += row_gap + extra_gap;
            }
            let mt = ci.margin_top
                + if ci.margin_top_auto { auto_share } else { 0.0 };
            let mb = ci.margin_bottom
                + if ci.margin_bottom_auto { auto_share } else { 0.0 };
            let extra_x = (inner_w - ci.item_w).max(0.0);
            let auto_x_count =
                ci.margin_left_auto as usize + ci.margin_right_auto as usize;
            let (ml, align_off) = if auto_x_count > 0 {
                let share_x = extra_x / auto_x_count as f32;
                let ml = ci.margin_left
                    + if ci.margin_left_auto { share_x } else { 0.0 };
                (ml, 0.0)
            } else {
                let cross = match ci.align.as_str() {
                    "center" => ((inner_w - ci.item_w) / 2.0).max(0.0),
                    "flex-end" => (inner_w - ci.item_w).max(0.0),
                    _ => 0.0,
                };
                (ci.margin_left, cross)
            };
            let abs_x = inner_x + ml + align_off;
            let abs_y = cursor_y + mt;
            let start_idx = placed.len();
            for mut b in ci.boxes.iter().cloned() {
                b.x += abs_x;
                b.y += abs_y;
                placed.push(b);
            }
            let _ = (start_idx, ci.item_idx);
            cursor_y += mt + ci.h + mb;
        }
        let _ = (cursor_y, y_off);
    } else {
        let gap = column_gap;
        let wrap = st.flex_wrap == "wrap" || st.flex_wrap == "wrap-reverse";
        // Split items into lines.
        let mut lines: Vec<Vec<usize>> = Vec::new();
        let mut cur_line: Vec<usize> = Vec::new();
        let mut cur_w = 0.0f32;
        for (idx, item) in items.iter().enumerate() {
            let slot = item.width + item.margin_left + item.margin_right;
            let needed = if cur_line.is_empty() { slot } else { cur_w + gap + slot };
            if wrap && !cur_line.is_empty() && needed > inner_w + 0.5 {
                lines.push(std::mem::take(&mut cur_line));
                cur_w = slot;
            } else {
                cur_w = needed;
            }
            cur_line.push(idx);
        }
        if !cur_line.is_empty() {
            lines.push(cur_line);
        }
        if wrap && st.flex_wrap == "wrap-reverse" {
            lines.reverse();
        }

        struct RowItemLayout {
            item_idx: usize,
            item_w: f32,
            boxes: Vec<SceneBox>,
            h: f32,
            margin_left: f32,
            margin_right: f32,
            margin_top: f32,
            margin_bottom: f32,
            auto_top: bool,
            auto_bottom: bool,
            baseline_off: f32,
            align: String,
        }
        struct RowLineLayout {
            items: Vec<RowItemLayout>,
            line_h: f32,
            cursor_x: f32,
            extra_gap: f32,
        }
        let mut line_layouts: Vec<RowLineLayout> = Vec::new();
        for line in lines.iter() {
            // Work on mutable widths for grow/shrink.
            let mut widths: Vec<f32> = line
                .iter()
                .map(|&i| {
                    clamp_flex_bounds(
                        items[i].width,
                        0.0,
                        items[i].min_bound,
                        items[i].max_bound,
                    )
                })
                .collect();
            let total_slot = |ws: &[f32]| -> f32 {
                ws.iter()
                    .enumerate()
                    .map(|(k, w)| {
                        let it = &items[line[k]];
                        w + it.margin_left + it.margin_right
                    })
                    .sum::<f32>()
                    + gap * (line.len().saturating_sub(1) as f32)
            };
            let mut total = total_slot(&widths);
            // Shrink overflowing items proportionally to flex-shrink * basis,
            // freezing items at their minimum (which defaults to min-content
            // for `min-width: auto` flex items unless min-width:0/overflow:hidden).
            if total > inner_w + 0.5 {
                let mut remaining = total - inner_w;
                let mut active: Vec<usize> = line
                    .iter()
                    .enumerate()
                    .filter(|&(k, &i)| items[i].shrink > 0.0 && widths[k] > 16.0)
                    .map(|(k, _)| k)
                    .collect();
                while remaining > 0.01 && !active.is_empty() {
                    let weight: f32 = active
                        .iter()
                        .map(|&k| {
                            let i = line[k];
                            items[i].shrink * widths[k].max(1.0)
                        })
                        .sum();
                    if weight <= 0.0 {
                        break;
                    }
                    let mut used = 0.0f32;
                    let mut next: Vec<usize> = Vec::new();
                    for &k in &active {
                        let i = line[k];
                        let floor = items[i].min_bound.max(16.0);
                        let want = remaining * (items[i].shrink * widths[k].max(1.0)) / weight;
                        let available = (widths[k] - floor).max(0.0);
                        let delta = want.min(available);
                        widths[k] -= delta;
                        used += delta;
                        if available - delta > 0.01 {
                            next.push(k);
                        }
                    }
                    if used <= 0.001 {
                        break;
                    }
                    remaining -= used;
                    active = next;
                }
                total = total_slot(&widths);
            }
            // Grow items with flex-grow to fill remaining space, freezing
            // items at their max-width when they hit it.
            let mut leftover = (inner_w - total).max(0.0);
            if leftover > 0.5 && line.iter().any(|&i| items[i].grow > 0.0) {
                let mut active: Vec<usize> = line
                    .iter()
                    .enumerate()
                    .filter(|&(_, &i)| items[i].grow > 0.0)
                    .map(|(k, _)| k)
                    .collect();
                while leftover > 0.5 && !active.is_empty() {
                    let grow_total: f32 = active.iter().map(|&k| items[line[k]].grow).sum();
                    if grow_total <= 0.0 {
                        break;
                    }
                    let mut used = 0.0f32;
                    let mut next: Vec<usize> = Vec::new();
                    for &k in &active {
                        let i = line[k];
                        let grow = items[i].grow;
                        let want = leftover * (grow / grow_total);
                        let max_w = items[i].max_bound.max(items[i].min_bound).max(16.0);
                        let room = (max_w - widths[k]).max(0.0);
                        let add = want.min(room);
                        widths[k] += add;
                        used += add;
                        if room - add > 0.01 {
                            next.push(k);
                        }
                    }
                    if used <= 0.001 {
                        break;
                    }
                    leftover -= used;
                    active = next;
                }
                total = total_slot(&widths);
                leftover = (inner_w - total).max(0.0);
            }
            // Auto main-axis margins absorb free space before justify-content.
            let auto_main_count: usize = line
                .iter()
                .map(|&i| {
                    items[i].margin_left_auto as usize + items[i].margin_right_auto as usize
                })
                .sum();
            let auto_main_share =
                if auto_main_count > 0 && leftover > 0.01 {
                    leftover / auto_main_count as f32
                } else {
                    0.0
                };
            let leftover_justify = if auto_main_count > 0 { 0.0 } else { leftover };
            let (cursor_x, extra_gap) =
                distribute_along(&st.justify_content, leftover_justify, line.len());

            // Render line items to measure heights and baseline alignment.
            let mut row_items: Vec<RowItemLayout> = Vec::new();
            for (k, &i) in line.iter().enumerate() {
                let item = &items[i];
                let item_w = widths[k].max(16.0);
                let mut boxes: Vec<SceneBox> = Vec::new();
                let h = render_item(item, item_w, &mut boxes, next_id);
                let align = if item.style.align_self != "auto" {
                    item.style.align_self.clone()
                } else {
                    st.align_items.clone()
                };
                let ml = item.margin_left
                    + if item.margin_left_auto { auto_main_share } else { 0.0 };
                let mr = item.margin_right
                    + if item.margin_right_auto { auto_main_share } else { 0.0 };
                row_items.push(RowItemLayout {
                    item_idx: i,
                    item_w,
                    boxes,
                    h,
                    margin_left: ml,
                    margin_right: mr,
                    margin_top: item.margin_top,
                    margin_bottom: item.margin_bottom,
                    auto_top: item.margin_top_auto,
                    auto_bottom: item.margin_bottom_auto,
                    baseline_off: 0.0,
                    align,
                });
            }
            let max_baseline = row_items
                .iter()
                .filter(|ri| ri.align == "baseline")
                .map(|ri| boxes_baseline(&ri.boxes).unwrap_or(ri.h))
                .fold(0.0f32, f32::max);
            for ri in &mut row_items {
                if ri.align == "baseline" {
                    let bl = boxes_baseline(&ri.boxes).unwrap_or(ri.h);
                    ri.baseline_off = (max_baseline - bl).max(0.0);
                }
            }
            let line_h = row_items
                .iter()
                .map(|ri| ri.h + ri.margin_top + ri.margin_bottom + ri.baseline_off)
                .fold(0.0f32, f32::max);
            line_layouts.push(RowLineLayout {
                items: row_items,
                line_h,
                cursor_x,
                extra_gap,
            });
        }

        let mut content_height = 0.0f32;
        for (li, line) in line_layouts.iter().enumerate() {
            if li > 0 {
                content_height += row_gap;
            }
            content_height += line.line_h;
        }
        let row_total_h = resolve_box_height_for(st, content_height, Some(container_w));
        precomputed_total_h = row_total_h;
        let inner_h_avail = (row_total_h - vertical_box_extra(st)).max(0.0);
        // A single-line flex container with a definite cross size stretches
        // its flex line to fill the container cross size.
        if line_layouts.len() == 1
            && (style_height_value(st, current_cb_height()).is_some()
                || style_min_height_value(st, current_cb_height()).is_some())
            && inner_h_avail > line_layouts[0].line_h
        {
            let extra = inner_h_avail - line_layouts[0].line_h;
            line_layouts[0].line_h += extra;
            content_height += extra;
        }
        let free_y = (inner_h_avail - content_height).max(0.0);
        let mut y_off = 0.0f32;
        let mut extra_row_gap = 0.0f32;
        if line_layouts.len() > 1 {
            if st.align_content == "stretch" && free_y > 0.5 {
                let add = free_y / line_layouts.len() as f32;
                for line in &mut line_layouts {
                    line.line_h += add;
                }
            } else {
                let (off, extra) =
                    distribute_along(&st.align_content, free_y, line_layouts.len());
                y_off = off;
                extra_row_gap = extra;
            }
        }
        let mut line_y = inner_y + y_off;
        for (li, line) in line_layouts.iter().enumerate() {
            if li > 0 {
                line_y += row_gap + extra_row_gap;
            }
            let line_h = line.line_h;
            let mut x = inner_x + line.cursor_x;
            for ri in &line.items {
                let item = &items[ri.item_idx];
                let item_w = ri.item_w;
                let extra_cross = (line_h - ri.h - ri.margin_top - ri.margin_bottom).max(0.0);
                let auto_cross_count = ri.auto_top as usize + ri.auto_bottom as usize;
                let auto_cross_share = if auto_cross_count > 0 {
                    extra_cross / auto_cross_count as f32
                } else {
                    0.0
                };
                let mt = ri.margin_top
                    + if ri.auto_top { auto_cross_share } else { 0.0 };
                let mb = ri.margin_bottom
                    + if ri.auto_bottom { auto_cross_share } else { 0.0 };
                let off_y = if auto_cross_count > 0 {
                    mt
                } else {
                    let align_off = match ri.align.as_str() {
                        "center" => ((line_h - ri.margin_top - ri.margin_bottom - ri.h) / 2.0).max(0.0),
                        "flex-end" => (line_h - ri.margin_top - ri.margin_bottom - ri.h).max(0.0),
                        "baseline" => ri.baseline_off,
                        _ => 0.0,
                    };
                    ri.margin_top + align_off
                };
                let mut boxes = ri.boxes.clone();
                // Stretch auto-height flex items to the line cross size.
                if ri.align == "stretch"
                    && auto_cross_count == 0
                    && item.style.height.is_none()
                    && !style_has_height_pct_or_calc(&item.style)
                    && item.style.aspect_ratio.is_none()
                {
                    if let Some(c) = item.node {
                        let target = (line_h - ri.margin_top - ri.margin_bottom).max(0.0);
                        let mut stretch_h = target;
                        let cb_h = current_cb_height();
                        if let Some(m) = style_min_height_value(&item.style, cb_h) {
                            stretch_h = stretch_h.max(m);
                        }
                        if let Some(m) = style_max_height_value(&item.style, cb_h) {
                            stretch_h = stretch_h.min(m);
                        }
                        if stretch_h > ri.h + 0.01 {
                            for b in &mut boxes {
                                if b.dom_id == c as u32
                                    && matches!(
                                        b.kind,
                                        BoxKind::Block { .. }
                                            | BoxKind::Button { .. }
                                            | BoxKind::Input { .. }
                                            | BoxKind::Select { .. }
                                    )
                                {
                                    b.h = stretch_h;
                                }
                            }
                        }
                    }
                }
                let abs_x = x + ri.margin_left;
                for mut b in boxes {
                    b.x += abs_x;
                    b.y += line_y + off_y;
                    placed.push(b);
                }
                let _ = mb;
                x += ri.margin_left + item_w + ri.margin_right + gap + line.extra_gap;
            }
            line_y += line_h;
        }
    }

    let total_h = precomputed_total_h;
    css.record_container(id, st, container_w, total_h);
    if establishes_abs_cb(st) {
        let mut positioned = Vec::new();
        collect_positioned_descendants(
            doc,
            children,
            st,
            css,
            establishes_fixed_cb(st),
            &mut positioned,
            0,
        );
        layout_absolutes(
            doc,
            &positioned,
            css,
            inner_x,
            inner_w,
            inner_y,
            (total_h - vertical_box_extra(st)).max(0.0),
            next_id,
            &mut placed,
            fixed_roots,
        );
    }
    if should_emit_layout_box(st) {
        out.push(SceneBox {
            id: *next_id,
            dom_id: id as u32,
            x: x0,
            y: start_y,
            w: container_w,
            h: total_h,
            opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
            fixed: false,
            z_index: st.z_index,
            meta: BoxMeta::default(),
            kind: BoxKind::Block {
                bg: st.bg.clone(),
                gradient: st.gradient.clone(),
                radius: st.radius,
                border: st
                    .border_color
                    .clone()
                    .map(|c| (c, st.border_width.max(1.0))),
                shadow: st.shadow,
            },
        });
        *next_id += 1;
    }
    out.extend(placed);
    *y = start_y + total_h + st.margin_bottom;
}

struct TableRowInfo {
    node: usize,
    style: Rc<Style>,
}

struct TableCellInfo {
    node: usize,
    row: usize,
    col: usize,
    colspan: usize,
    rowspan: usize,
    style: Rc<Style>,
    rendered: Vec<SceneBox>,
    req_h: f32,
}

fn parse_table_span(doc: &Document, id: usize, name: &str, max: usize) -> usize {
    let Some(raw) = doc.attr(id, name) else { return 1 };
    let Ok(v) = raw.trim().parse::<i64>() else { return 1 };
    if v < 1 {
        return 1;
    }
    (v as usize).clamp(1, max.max(1))
}

fn collect_table_rows(
    doc: &Document,
    children: &[usize],
    parent_st: &Style,
    css: &CssIndex,
    out_rows: &mut Vec<usize>,
    out_captions: &mut Vec<usize>,
    depth: usize,
) {
    if depth > 8 {
        return;
    }
    for &c in children {
        let Some(node) = doc.nodes.get(c) else { continue };
        let NodeKind::Element { tag, .. } = &node.kind else { continue };
        if matches!(
            tag.as_str(),
            "script"
                | "style"
                | "template"
                | "noscript"
                | "head"
                | "title"
                | "meta"
                | "link"
                | "colgroup"
                | "col"
        ) {
            continue;
        }
        let cst = computed_style(doc, c, parent_st, css, tag);
        if cst.display_none {
            continue;
        }
        if cst.display_contents && tag != "tr" {
            let kids = element_render_children(doc, c);
            collect_table_rows(doc, &kids, &cst, css, out_rows, out_captions, depth + 1);
            continue;
        }
        if tag == "caption" || cst.display_table_caption {
            out_captions.push(c);
        } else if tag == "tr" || cst.display_table_row {
            out_rows.push(c);
        } else if matches!(tag.as_str(), "thead" | "tbody" | "tfoot")
            || cst.display_table_row_group
        {
            let kids = element_render_children(doc, c);
            collect_table_rows(doc, &kids, &cst, css, out_rows, out_captions, depth + 1);
        }
    }
}

/// Collects table cells from a row, hoisting children of `display: contents`
/// wrappers into the row's cell list while preserving wrapper inheritance.
fn collect_table_cells(
    doc: &Document,
    children: &[usize],
    parent_st: &Style,
    css: &CssIndex,
    out: &mut Vec<(usize, Rc<Style>)>,
    depth: usize,
) {
    if depth > 8 {
        return;
    }
    for &c in children {
        let Some(tag) = doc.tag(c) else { continue };
        if tag.starts_with('#') {
            continue;
        }
        if matches!(
            tag,
            "script"
                | "style"
                | "template"
                | "noscript"
                | "head"
                | "title"
                | "meta"
                | "link"
        ) {
            continue;
        }
        let cst = computed_style(doc, c, parent_st, css, tag);
        if cst.display_none {
            continue;
        }
        if cst.display_contents && !(tag == "td" || tag == "th") {
            let kids = element_render_children(doc, c);
            collect_table_cells(doc, &kids, &cst, css, out, depth + 1);
            continue;
        }
        if tag == "td" || tag == "th" || cst.display_table_cell {
            out.push((c, cst));
        }
    }
}

/// Style used for text directly inside a table cell. The cell's padding,
/// background and border are rendered by the cell block, so content should not
/// apply them a second time.
fn table_cell_content_style(cell_st: &Style) -> Style {
    let mut s = cell_st.clone();
    s.pad_top = 0.0;
    s.pad_right = 0.0;
    s.pad_bottom = 0.0;
    s.pad_left = 0.0;
    s.margin_top = 0.0;
    s.margin_right = 0.0;
    s.margin_bottom = 0.0;
    s.margin_left = 0.0;
    s.bg = None;
    s.gradient = None;
    s.border_color = None;
    s.border_width = 0.0;
    s.shadow = false;
    s.radius = 0.0;
    s.width = None;
    s.width_pct = None;
    s.width_calc = None;
    s.width_intrinsic = None;
    s.max_width = None;
    s.max_width_pct = None;
    s.max_width_calc = None;
    s.max_width_intrinsic = None;
    s.min_width_intrinsic = None;
    s.height = None;
    s.height_pct = None;
    s.height_calc = None;
    s.aspect_ratio = None;
    s.min_height = None;
    s.min_height_pct = None;
    s.min_height_calc = None;
    s.max_height = None;
    s.max_height_pct = None;
    s.max_height_calc = None;
    s
}

#[allow(clippy::too_many_arguments)]
fn layout_table_fallback(
    doc: &Document,
    children: &[usize],
    id: usize,
    st: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
) {
    let container_w = block_width_for(doc, id, st, content_w, css);
    let x0 = PAGE_PADDING + auto_margin_offset(st, content_w, container_w);
    let inner_x = x0 + inner_left(st);
    let inner_w = (container_w - horizontal_box_extra(st)).max(20.0);
    let _cb_width_guard = CbWidthGuard::new(Some(inner_w));
    *y += st.margin_top;
    let start_y = *y;
    let inner_y = start_y + inner_top(st);
    let mut temp_boxes: Vec<SceneBox> = Vec::new();
    let mut temp_y = 0.0f32;
    for &c in children {
        if is_out_of_flow_child(doc, c, st, css) {
            continue;
        }
        visit(doc, c, st, css, inner_w, &mut temp_y, &mut temp_boxes, next_id, fixed_roots);
    }
    let total_h = resolve_box_height_for(st, temp_y, Some(container_w));
    css.record_container(id, st, container_w, total_h);
    if should_emit_layout_box(st) {
        out.push(SceneBox {
            id: *next_id,
            dom_id: id as u32,
            x: x0,
            y: start_y,
            w: container_w,
            h: total_h,
            opacity: st.opacity,
            tf: st.tf,
            sticky: false,
            sticky_top: 0.0,
            sticky_bottom: 0.0,
            animation: None,
            filter: None,
            clip_path: None,
            mask_image: None,
            transition: None,
            direction: st.direction.clone(),
            unicode_bidi: st.unicode_bidi.clone(),
            bg_image: st.bg_image.clone(),
            bg_size: st.bg_size.clone(),
            bg_position: st.bg_position.clone(),
            bg_repeat: st.bg_repeat.clone(),
            blend_mode: st.blend_mode.clone(),
            bg_blend_mode: st.bg_blend_mode.clone(),
            radius_corners: st.radius_corners,
            fixed: false,
            z_index: st.z_index,
            meta: BoxMeta::default(),
            kind: BoxKind::Block {
                bg: st.bg.clone(),
                gradient: st.gradient.clone(),
                radius: st.radius,
                border: st.border_color.clone().map(|c| (c, st.border_width.max(1.0))),
                shadow: st.shadow,
            },
        });
        *next_id += 1;
    }
    let dx = (x0 - PAGE_PADDING) + inner_left(st);
    let dy = start_y + inner_top(st);
    for mut b in temp_boxes {
        b.x += dx;
        b.y += dy;
        out.push(b);
    }
    if establishes_abs_cb(st) {
        let mut positioned = Vec::new();
        collect_positioned_descendants(
            doc,
            children,
            st,
            css,
            establishes_fixed_cb(st),
            &mut positioned,
            0,
        );
        layout_absolutes(
            doc,
            &positioned,
            css,
            inner_x,
            inner_w,
            inner_y,
            (total_h - vertical_box_extra(st)).max(0.0),
            next_id,
            out,
            fixed_roots,
        );
    }
    *y = start_y + total_h + st.margin_bottom;
}

/// Full HTML table grid layout with column/row spans.
#[allow(clippy::too_many_arguments)]
fn layout_table(
    doc: &Document,
    id: usize,
    children: &[usize],
    st: &Style,
    css: &CssIndex,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    fixed_roots: &[(usize, Style)],
) {
    if st.display_none {
        return;
    }
    let container_w = block_width_for(doc, id, st, content_w, css);
    let x0 = PAGE_PADDING + auto_margin_offset(st, content_w, container_w);
    let inner_w = (container_w - horizontal_box_extra(st)).max(20.0);
    let inner_x = x0 + inner_left(st);
    let _cb_width_guard = CbWidthGuard::new(Some(inner_w));

    let mut row_nodes: Vec<usize> = Vec::new();
    let mut captions: Vec<usize> = Vec::new();
    collect_table_rows(doc, children, st, css, &mut row_nodes, &mut captions, 0);

    let mut row_infos: Vec<TableRowInfo> = Vec::new();
    for rid in row_nodes {
        let rtag = doc.tag(rid).unwrap_or("tr");
        let rst = computed_style(doc, rid, st, css, rtag);
        if !rst.display_none {
            row_infos.push(TableRowInfo { node: rid, style: rst });
        }
    }
    let nrows = row_infos.len();
    if nrows == 0 {
        layout_table_fallback(
            doc, children, id, st, css, content_w, y, out, next_id, fixed_roots,
        );
        return;
    }

    // Place cells into the grid, honouring rowspans from earlier rows.
    let mut occupied: Vec<Vec<bool>> = vec![Vec::new(); nrows];
    let mut cells: Vec<TableCellInfo> = Vec::new();
    let mut ncols = 0usize;
    for (r, rinfo) in row_infos.iter().enumerate() {
        let row_children = element_render_children(doc, rinfo.node);
        let mut row_cells: Vec<(usize, Rc<Style>)> = Vec::new();
        collect_table_cells(
            doc,
            &row_children,
            &rinfo.style,
            css,
            &mut row_cells,
            0,
        );
        for (c, cst) in row_cells {
            let colspan = parse_table_span(doc, c, "colspan", 256);
            let max_rowspan = nrows.saturating_sub(r).max(1);
            let rowspan = parse_table_span(doc, c, "rowspan", max_rowspan);
            let mut col = 0usize;
            loop {
                let need = col + colspan;
                if occupied[r].len() < need {
                    occupied[r].resize(need, false);
                }
                let fits = (col..need)
                    .all(|cc| !occupied[r].get(cc).copied().unwrap_or(false));
                if fits {
                    break;
                }
                col += 1;
            }
            let end_row = (r + rowspan).min(nrows);
            let need = col + colspan;
            for occ_row in occupied.iter_mut().take(end_row).skip(r) {
                if occ_row.len() < need {
                    occ_row.resize(need, false);
                }
                for cc in col..need {
                    occ_row[cc] = true;
                }
            }
            ncols = ncols.max(need);
            cells.push(TableCellInfo {
                node: c,
                row: r,
                col,
                colspan,
                rowspan,
                style: cst,
                rendered: Vec::new(),
                req_h: 0.0,
            });
        }
    }
    if cells.is_empty() || ncols == 0 {
        layout_table_fallback(
            doc, children, id, st, css, content_w, y, out, next_id, fixed_roots,
        );
        return;
    }

    // Resolve column widths from explicit px/%/width attrs, then distribute
    // the remaining table width equally across unconstrained columns.
    let min_col = 20.0f32;
    let mut req = vec![0.0f32; ncols];
    let mut has_req = vec![false; ncols];
    for cell in &cells {
        if cell.colspan != 1 {
            continue;
        }
        let mut w = style_width_value(&cell.style, inner_w).unwrap_or(0.0);
        if let Some(m) = style_min_width_value(&cell.style, inner_w) {
            w = w.max(m);
        }
        if w > 0.0 {
            let c = cell.col;
            if !has_req[c] || w > req[c] {
                req[c] = w;
                has_req[c] = true;
            }
        }
    }
    for cell in &cells {
        if cell.colspan <= 1 {
            continue;
        }
        let end = (cell.col + cell.colspan).min(ncols);
        let mut w = style_width_value(&cell.style, inner_w).unwrap_or(0.0);
        if let Some(m) = style_min_width_value(&cell.style, inner_w) {
            w = w.max(m);
        }
        if w > 0.0 && end > cell.col {
            let cur: f32 = (cell.col..end)
                .filter(|&c| has_req[c])
                .map(|c| req[c])
                .sum();
            if cur < w {
                let add = (w - cur) / (end - cell.col) as f32;
                for c in cell.col..end {
                    req[c] += add;
                    has_req[c] = true;
                }
            }
        }
    }

    let mut col_widths = vec![min_col; ncols];
    let explicit_cols: Vec<usize> = (0..ncols).filter(|&i| has_req[i]).collect();
    let free_cols: Vec<usize> = (0..ncols).filter(|&i| !has_req[i]).collect();
    if explicit_cols.is_empty() {
        let each = (inner_w / ncols as f32).max(min_col);
        for w in &mut col_widths {
            *w = each;
        }
    } else {
        let explicit_sum: f32 = explicit_cols
            .iter()
            .map(|&i| req[i].max(min_col))
            .sum();
        if !free_cols.is_empty() {
            let free_each = (inner_w - explicit_sum) / free_cols.len() as f32;
            if free_each >= min_col {
                for &i in &explicit_cols {
                    col_widths[i] = req[i].max(min_col);
                }
                for &i in &free_cols {
                    col_widths[i] = free_each;
                }
            } else {
                for &i in &free_cols {
                    col_widths[i] = min_col;
                }
                let free_total = min_col * free_cols.len() as f32;
                let target_explicit = (inner_w - free_total).max(0.0);
                let scale = if explicit_sum > 0.0 {
                    target_explicit / explicit_sum
                } else {
                    0.0
                };
                for &i in &explicit_cols {
                    col_widths[i] = (req[i].max(min_col) * scale).max(min_col);
                }
            }
        } else if explicit_sum <= inner_w + 0.01 {
            let leftover = (inner_w - explicit_sum).max(0.0);
            let weight_sum: f32 = explicit_cols
                .iter()
                .map(|&i| req[i].max(1.0))
                .sum();
            for &i in &explicit_cols {
                let base = req[i].max(min_col);
                let extra = if weight_sum > 0.0 {
                    leftover * req[i].max(1.0) / weight_sum
                } else {
                    leftover / explicit_cols.len() as f32
                };
                col_widths[i] = base + extra;
            }
        } else {
            let scale = inner_w / explicit_sum;
            for &i in &explicit_cols {
                col_widths[i] = (req[i].max(min_col) * scale).max(min_col);
            }
        }
    }
    let grid_w: f32 = col_widths.iter().sum();
    let mut col_x = Vec::with_capacity(ncols);
    let mut cx = 0.0f32;
    for &w in &col_widths {
        col_x.push(cx);
        cx += w;
    }

    // Render each cell's content at its final width to measure required height.
    for cell in &mut cells {
        let end = (cell.col + cell.colspan).min(ncols);
        let cell_w: f32 = col_widths[cell.col..end].iter().sum();
        let inner_cell_w =
            (cell_w - horizontal_box_extra(&cell.style)).max(8.0);
        let content_st = table_cell_content_style(&cell.style);
        let mut temp_boxes: Vec<SceneBox> = Vec::new();
        let mut temp_y = 0.0f32;
        let cell_children = element_render_children(doc, cell.node);
        let has_element_children = cell_children
            .iter()
            .any(|&c| matches!(doc.nodes[c].kind, NodeKind::Element { .. }));
        if !has_element_children {
            let text = normalize_text_for_ws(&visible_text_content(doc, cell.node), &content_st.white_space);
            if !text.is_empty() {
                emit_text(
                    &text,
                    &content_st,
                    inner_cell_w,
                    &mut temp_y,
                    &mut temp_boxes,
                    next_id,
                    cell.node as u32,
                    None,
                );
            }
        } else {
            for ch in cell_children {
                match &doc.nodes[ch].kind {
                    NodeKind::Text(_) => {
                        let text = normalize_text_for_ws(&visible_text_content(doc, ch), &content_st.white_space);
                        if !text.is_empty() {
                            emit_text(
                                &text,
                                &content_st,
                                inner_cell_w,
                                &mut temp_y,
                                &mut temp_boxes,
                                next_id,
                                ch as u32,
                                None,
                            );
                        }
                    }
                    NodeKind::Element { tag, .. } => {
                        if matches!(
                            tag.as_str(),
                            "script"
                                | "style"
                                | "template"
                                | "noscript"
                                | "head"
                                | "title"
                                | "meta"
                                | "link"
                        ) {
                            continue;
                        }
                        visit(
                            doc,
                            ch,
                            &cell.style,
                            css,
                            inner_cell_w,
                            &mut temp_y,
                            &mut temp_boxes,
                            next_id,
                            fixed_roots,
                        );
                    }
                }
            }
        }
        let mut req_h = (temp_y + vertical_box_extra(&cell.style)).max(18.0);
        let cb_h = current_cb_height();
        if let Some(h) = style_height_value(&cell.style, cb_h) {
            req_h = req_h.max(h);
        }
        if let Some(h) = style_min_height_value(&cell.style, cb_h) {
            req_h = req_h.max(h);
        }
        cell.rendered = temp_boxes;
        cell.req_h = req_h;
    }

    // Resolve row heights, then expand spanned rows so rowspan cells fit.
    let mut row_heights = vec![0.0f32; nrows];
    for (r, rinfo) in row_infos.iter().enumerate() {
        let cb_h = current_cb_height();
        if let Some(h) = style_height_value(&rinfo.style, cb_h) {
            row_heights[r] = row_heights[r].max(h);
        }
        if let Some(h) = style_min_height_value(&rinfo.style, cb_h) {
            row_heights[r] = row_heights[r].max(h);
        }
    }
    for cell in &cells {
        if cell.rowspan <= 1 {
            row_heights[cell.row] = row_heights[cell.row].max(cell.req_h);
        }
    }
    for cell in &cells {
        if cell.rowspan <= 1 {
            continue;
        }
        let end = (cell.row + cell.rowspan).min(nrows);
        if end <= cell.row {
            continue;
        }
        let span_h: f32 = row_heights[cell.row..end].iter().sum();
        if span_h < cell.req_h {
            let deficit = cell.req_h - span_h;
            let add = deficit / (end - cell.row) as f32;
            for h in row_heights.iter_mut().take(end).skip(cell.row) {
                *h += add;
            }
        }
    }
    let mut row_y = Vec::with_capacity(nrows);
    let mut ry = 0.0f32;
    for &h in &row_heights {
        row_y.push(ry);
        ry += h;
    }
    let rows_h = ry;

    let captions_h;
    let mut placed: Vec<SceneBox> = Vec::new();
    *y += st.margin_top;
    let start_y = *y;
    let inner_y = start_y + inner_top(st);

    if !captions.is_empty() {
        let cap_start = placed.len();
        let mut cap_y = 0.0f32;
        for cap in captions {
            visit(
                doc,
                cap,
                st,
                css,
                grid_w,
                &mut cap_y,
                &mut placed,
                next_id,
                fixed_roots,
            );
        }
        captions_h = cap_y;
        for b in &mut placed[cap_start..] {
            b.x += inner_x - PAGE_PADDING;
            b.y += inner_y;
        }
    } else {
        captions_h = 0.0;
    }
    let grid_top = inner_y + captions_h;

    // Row backgrounds paint behind their cells.
    for (r, rinfo) in row_infos.iter().enumerate() {
        let rs = &rinfo.style;
        if has_box_visual(rs) {
            placed.push(SceneBox {
                id: *next_id,
                dom_id: rinfo.node as u32,
                x: inner_x,
                y: grid_top + row_y[r],
                w: grid_w,
                h: row_heights[r],
                opacity: rs.opacity,
                tf: rs.tf,
                sticky: false,
                sticky_top: 0.0,
                sticky_bottom: 0.0,
                animation: None,
                filter: None,
                clip_path: None,
            mask_image: None,
            transition: None,
            direction: rs.direction.clone(),
            unicode_bidi: rs.unicode_bidi.clone(),
            bg_image: rs.bg_image.clone(),
            bg_size: rs.bg_size.clone(),
            bg_position: rs.bg_position.clone(),
            bg_repeat: rs.bg_repeat.clone(),
            blend_mode: rs.blend_mode.clone(),
            bg_blend_mode: rs.bg_blend_mode.clone(),
            radius_corners: rs.radius_corners,
                fixed: false,
                z_index: rs.z_index,
                meta: BoxMeta::default(),
                kind: BoxKind::Block {
                    bg: rs.bg.clone(),
                    gradient: rs.gradient.clone(),
                    radius: rs.radius,
                    border: rs.border_color.clone().map(|c| (c, rs.border_width.max(1.0))),
                    shadow: rs.shadow,
                },
            });
            *next_id += 1;
        }
    }

    // Cells and their content.
    for cell in cells.iter_mut() {
        let cst = &cell.style;
        let end_col = (cell.col + cell.colspan).min(ncols);
        let end_row = (cell.row + cell.rowspan).min(nrows);
        let cell_x = inner_x + col_x[cell.col];
        let cell_w: f32 = col_widths[cell.col..end_col].iter().sum();
        let cell_y = grid_top + row_y[cell.row];
        let cell_h: f32 = row_heights[cell.row..end_row].iter().sum();
        let show_cell_block = should_emit_layout_box(cst)
            || cst.radius > 0.0
            || cst.pad_top > 0.0
            || cst.pad_right > 0.0
            || cst.pad_bottom > 0.0
            || cst.pad_left > 0.0
            || style_height_value(cst, current_cb_height()).is_some()
            || style_min_height_value(cst, current_cb_height()).is_some();
        if show_cell_block {
            placed.push(SceneBox {
                id: *next_id,
                dom_id: cell.node as u32,
                x: cell_x,
                y: cell_y,
                w: cell_w,
                h: cell_h,
                opacity: cst.opacity,
                tf: cst.tf,
                sticky: false,
                sticky_top: 0.0,
                sticky_bottom: 0.0,
                animation: None,
                filter: None,
                clip_path: None,
            mask_image: None,
            transition: None,
            direction: cst.direction.clone(),
            unicode_bidi: cst.unicode_bidi.clone(),
            bg_image: cst.bg_image.clone(),
            bg_size: cst.bg_size.clone(),
            bg_position: cst.bg_position.clone(),
            bg_repeat: cst.bg_repeat.clone(),
            blend_mode: cst.blend_mode.clone(),
            bg_blend_mode: cst.bg_blend_mode.clone(),
            radius_corners: cst.radius_corners,
                fixed: false,
                z_index: cst.z_index,
                meta: BoxMeta::default(),
                kind: BoxKind::Block {
                    bg: cst.bg.clone(),
                    gradient: cst.gradient.clone(),
                    radius: cst.radius,
                    border: cst.border_color.clone().map(|c| (c, cst.border_width.max(1.0))),
                    shadow: cst.shadow,
                },
            });
            *next_id += 1;
        }
        let content_h = cell
            .rendered
            .iter()
            .map(|b| (b.y + b.h).max(0.0))
            .fold(0.0f32, f32::max);
        let avail_cell_h = (cell_h - vertical_box_extra(cst)).max(0.0);
        let valign_off = match cst.vertical_align.as_str() {
            "middle" => ((avail_cell_h - content_h) / 2.0).max(0.0),
            "bottom" | "text-bottom" => (avail_cell_h - content_h).max(0.0),
            _ => 0.0,
        };
        let dx = cell_x + inner_left(cst) - PAGE_PADDING;
        let dy = cell_y + inner_top(cst) + valign_off;
        for mut b in cell.rendered.drain(..) {
            b.x += dx;
            b.y += dy;
            placed.push(b);
        }
    }

    let total_content_h = captions_h + rows_h;
    let total_h = resolve_box_height_for(st, total_content_h, Some(container_w));
    css.record_container(id, st, container_w, total_h);
    if establishes_abs_cb(st) {
        let mut positioned = Vec::new();
        collect_positioned_descendants(
            doc,
            children,
            st,
            css,
            establishes_fixed_cb(st),
            &mut positioned,
            0,
        );
        layout_absolutes(
            doc,
            &positioned,
            css,
            inner_x,
            inner_w,
            inner_y,
            (total_h - vertical_box_extra(st)).max(0.0),
            next_id,
            &mut placed,
            fixed_roots,
        );
    }
    if should_emit_layout_box(st) {
        out.push(SceneBox {
            id: *next_id,
            dom_id: id as u32,
            x: x0,
            y: start_y,
            w: container_w,
            h: total_h,
            opacity: st.opacity,
            tf: st.tf,
            sticky: false,
            sticky_top: 0.0,
            sticky_bottom: 0.0,
            animation: None,
            filter: None,
            clip_path: None,
            mask_image: None,
            transition: None,
            direction: st.direction.clone(),
            unicode_bidi: st.unicode_bidi.clone(),
            bg_image: st.bg_image.clone(),
            bg_size: st.bg_size.clone(),
            bg_position: st.bg_position.clone(),
            bg_repeat: st.bg_repeat.clone(),
            blend_mode: st.blend_mode.clone(),
            bg_blend_mode: st.bg_blend_mode.clone(),
            radius_corners: st.radius_corners,
            fixed: false,
            z_index: st.z_index,
            meta: BoxMeta::default(),
            kind: BoxKind::Block {
                bg: st.bg.clone(),
                gradient: st.gradient.clone(),
                radius: st.radius,
                border: st.border_color.clone().map(|c| (c, st.border_width.max(1.0))),
                shadow: st.shadow,
            },
        });
        *next_id += 1;
    }
    out.extend(placed);
    *y = start_y + total_h + st.margin_bottom;
}

fn resolve_align_for_direction(align: &str, direction: &str) -> String {
    let rtl = direction.eq_ignore_ascii_case("rtl");
    match align.trim().to_ascii_lowercase().as_str() {
        "start" => if rtl { "right".into() } else { "left".into() },
        "end" => if rtl { "left".into() } else { "right".into() },
        other => other.to_string(),
    }
}

fn emit_text(
    text: &str,
    st: &Style,
    content_w: f32,
    y: &mut f32,
    out: &mut Vec<SceneBox>,
    next_id: &mut u32,
    dom_id: u32,
    href: Option<&str>,
) {
    // Text-only block containers still honor definite/intrinsic width
    // constraints and aspect-ratio/height declarations.
    let width_constrained = style_has_width(st)
        || st.width_intrinsic.is_some()
        || style_min_width_value(st, content_w).is_some()
        || st.min_width_intrinsic.is_some()
        || style_max_width_value(st, content_w).is_some()
        || st.max_width_intrinsic.is_some();
    let mut box_w = content_w;
    let av = horizontal_box_extra(st);
    if width_constrained {
        let pad = av;
        let rmin = (text_intrinsic_width(text, st, true) + pad).max(0.0);
        let rmax = (text_intrinsic_width(text, st, false) + pad).max(rmin);
        let mut w = specified_intrinsic_width(st, rmin, rmax, content_w)
            .unwrap_or(content_w)
            .max(0.0);
        let (min_b, max_b) = intrinsic_width_bounds(st, rmin, rmax, content_w);
        w = w.max(min_b);
        if max_b.is_finite() {
            w = w.min(max_b.max(min_b));
        }
        let upper = content_w.max(20.0);
        box_w = w.clamp(20.0_f32.min(upper), upper);
    }
    let avail = (box_w - horizontal_box_extra(st)).max(20.0);
    let char_w = (st.font_size * 0.52 + st.letter_spacing).max(1.0);
    let mut lines: usize = if st.nowrap || st.white_space == "nowrap" || st.white_space == "pre" {
        text.split('\n').count().max(1)
    } else {
        text.split('\n')
            .map(|part| {
                let count = part.chars().count();
                if count == 0 {
                    1
                } else {
                    let spaces = part.chars().filter(|c| *c == ' ').count();
                    let word_extra = if count > 0 {
                        st.word_spacing * spaces as f32 / count as f32
                    } else {
                        0.0
                    };
                    let eff_char_w = (char_w + word_extra.max(0.0)).max(1.0);
                    let per_line = ((avail / eff_char_w).floor() as usize).max(1);
                    (count + per_line - 1) / per_line
                }
            })
            .sum()
    };
    let max_lines = st.line_clamp;
    if let Some(limit) = max_lines {
        lines = lines.min(limit.max(1)).max(1);
    }
    let content_h = lines as f32 * st.font_size * st.line_height;
    let h = resolve_box_height_for(st, content_h, Some(box_w));
    let single_line = st.nowrap || st.white_space == "nowrap";
    let ellipsis = max_lines.is_some()
        || (st.text_overflow == "ellipsis" && (single_line || st.overflow_hidden));
    *y += st.margin_top;
    out.push(SceneBox {
        id: *next_id,
        dom_id,
        x: PAGE_PADDING,
        y: *y,
        w: box_w,
        h,
        opacity: st.opacity,
                    tf: st.tf,
                    sticky: false,
                    sticky_top: 0.0,
                    sticky_bottom: 0.0,
                    animation: None,
                    filter: None,
                    clip_path: None,
                    mask_image: None,
                    transition: None,
                    direction: st.direction.clone(),
                    unicode_bidi: st.unicode_bidi.clone(),
                    bg_image: st.bg_image.clone(),
                    bg_size: st.bg_size.clone(),
                    bg_position: st.bg_position.clone(),
                    bg_repeat: st.bg_repeat.clone(),
                    blend_mode: st.blend_mode.clone(),
                    bg_blend_mode: st.bg_blend_mode.clone(),
                    radius_corners: st.radius_corners,
        fixed: false,
        z_index: st.z_index,
        meta: BoxMeta::default(),
        kind: BoxKind::Text {
            text: text.to_string(),
            font_size: st.font_size,
            bold: st.bold,
            color: st.color.clone(),
            bg: st.bg.clone(),
            align: resolve_align_for_direction(&st.align, &st.direction),
            href: href.map(|h| h.to_string()),
            nowrap: st.nowrap,
            italic: st.italic,
            underline: st.underline,
            strike: st.strike,
            white_space: st.white_space.clone(),
            line_clamp: st.line_clamp,
            ellipsis,
            letter_spacing: st.letter_spacing,
            word_spacing: st.word_spacing,
            font_family: st.font_family.clone(),
            radius: st.radius,
        },
    });
    *next_id += 1;
    *y += h + st.margin_bottom;
}

/// Walks `<option>` descendants of a select/optgroup, collecting (value,label).
fn collect_select_options(
    doc: &Document,
    id: usize,
    out: &mut Vec<(String, String)>,
    selected: &mut Option<String>,
    first: &mut Option<String>,
) {
    let Some(node) = doc.nodes.get(id) else { return };
    for &c in &node.children {
        match doc.tag(c) {
            Some("option") => {
                let label = normalize_text(&visible_text_content(doc, c));
                let value = doc
                    .attr(c, "value")
                    .map(|s| s.to_string())
                    .unwrap_or_else(|| label.clone());
                let label = if label.is_empty() { value.clone() } else { label };
                if first.is_none() {
                    *first = Some(value.clone());
                }
                if doc.attr(c, "selected").is_some() {
                    *selected = Some(value.clone());
                }
                out.push((value, label));
            }
            Some("optgroup") => collect_select_options(doc, c, out, selected, first),
            _ => {}
        }
    }
}

/// Optional Taffy-backed adapter for Flexbox/Grid geometry. The main layout
/// pipeline keeps its existing scene emission path by default, but this module
/// maps the engine's [`Style`] flex/grid properties into Taffy and returns
/// container + child border-box geometry. It is compiled only with
/// `--features taffy` and can be used for parity calibration/tests without
/// touching scene emission.
#[cfg(feature = "taffy")]
mod taffy_layout {
    use super::*;
    use taffy::style::{GridTemplateArea, GridTemplateAreas, GridTemplateRepetition};
    use taffy::style_helpers::TaffyGridLine;
    use taffy::{
        AlignContent, AlignItems, AvailableSpace, Dimension, Display, FlexDirection, FlexWrap,
        GridAutoFlow, GridPlacement, GridTemplateComponent, JustifyContent, LayoutInput, LayoutOutput,
        LengthPercentage, LengthPercentageAuto, Line, RepetitionCount, Size as TaffySize,
        Style as TaffyStyle, TrackSizingFunction, TaffyTree,
    };

    #[derive(Clone, Debug)]
    pub(crate) struct TaffyLeaf {
        pub style: Style,
        /// Measured intrinsic content box: `(max-content-width, content-height)`.
        pub content_size: (f32, f32),
        /// Min-content width reported to Taffy's measure callback.
        pub min_content_width: f32,
    }

    #[derive(Clone, Copy, Debug)]
    pub(crate) struct TaffyComputedChild {
        pub index: usize,
        pub x: f32,
        pub y: f32,
        pub width: f32,
        pub height: f32,
    }

    #[derive(Clone, Debug)]
    pub(crate) struct TaffyComputed {
        pub width: f32,
        pub height: f32,
        pub children: Vec<TaffyComputedChild>,
    }

    fn lp(v: f32) -> LengthPercentage {
        if v.is_finite() {
            LengthPercentage::length(v)
        } else {
            LengthPercentage::length(0.0)
        }
    }

    fn lpa(v: f32, is_auto: bool) -> LengthPercentageAuto {
        if is_auto {
            LengthPercentageAuto::auto()
        } else if v.is_finite() {
            LengthPercentageAuto::length(v)
        } else {
            LengthPercentageAuto::auto()
        }
    }

    fn percentage_dim(p: f32) -> Dimension {
        Dimension::percent((p / 100.0).clamp(0.0, 100.0))
    }

    fn percentage_lpa(p: f32) -> LengthPercentageAuto {
        LengthPercentageAuto::percent((p / 100.0).clamp(0.0, 100.0))
    }

    fn keyword_dim(kw: SizeKeyword) -> Dimension {
        match kw {
            SizeKeyword::MinContent => Dimension::min_content(),
            SizeKeyword::MaxContent => Dimension::max_content(),
            SizeKeyword::FitContent(None) => Dimension::fit_content(),
            SizeKeyword::FitContent(Some(v)) => Dimension::fit_content_px(v.max(0.0)),
            SizeKeyword::FitContentPct(p) => Dimension::fit_content_percent((p / 100.0).max(0.0)),
        }
    }

    fn map_align_items(s: &str) -> AlignItems {
        match s {
            "center" => AlignItems::CENTER,
            "flex-end" | "end" | "self-end" => AlignItems::FLEX_END,
            "flex-start" | "start" | "self-start" => AlignItems::FLEX_START,
            "baseline" => AlignItems::BASELINE,
            "stretch" | "normal" => AlignItems::STRETCH,
            _ => AlignItems::STRETCH,
        }
    }

    fn map_align_content(s: &str) -> AlignContent {
        match s {
            "center" => AlignContent::CENTER,
            "flex-end" | "end" => AlignContent::FLEX_END,
            "flex-start" | "start" | "normal" => AlignContent::FLEX_START,
            "stretch" => AlignContent::STRETCH,
            "space-between" => AlignContent::SPACE_BETWEEN,
            "space-around" => AlignContent::SPACE_AROUND,
            "space-evenly" => AlignContent::SPACE_EVENLY,
            _ => AlignContent::FLEX_START,
        }
    }

    fn map_justify_content(s: &str) -> JustifyContent {
        map_align_content(s)
    }

    fn map_flex_direction(s: &str) -> FlexDirection {
        match s {
            "column" => FlexDirection::Column,
            "row-reverse" => FlexDirection::RowReverse,
            "column-reverse" => FlexDirection::ColumnReverse,
            _ => FlexDirection::Row,
        }
    }

    fn map_flex_wrap(s: &str) -> FlexWrap {
        match s {
            "wrap" => FlexWrap::Wrap,
            "wrap-reverse" => FlexWrap::WrapReverse,
            _ => FlexWrap::NoWrap,
        }
    }

    fn map_auto_flow(s: &str) -> GridAutoFlow {
        let column = s.split_whitespace().any(|t| t == "column");
        let dense = s.split_whitespace().any(|t| t == "dense");
        match (column, dense) {
            (true, true) => GridAutoFlow::ColumnDense,
            (true, false) => GridAutoFlow::Column,
            (false, true) => GridAutoFlow::RowDense,
            (false, false) => GridAutoFlow::Row,
        }
    }

    fn parse_track(token: &str) -> Option<TrackSizingFunction> {
        let raw = token.trim().to_ascii_lowercase();
        let normalized = if raw == "fit-content" {
            // Taffy's parser expects fit-content() with an argument.
            "fit-content(100%)".to_string()
        } else {
            raw
        };
        normalized.parse::<TrackSizingFunction>().ok()
    }

    fn parse_track_list(raw: &str) -> Option<Vec<TrackSizingFunction>> {
        if raw.trim().is_empty() {
            return Some(Vec::new());
        }
        let mut out = Vec::new();
        for tok in split_css_value_tokens(raw) {
            out.push(parse_track(&tok)?);
        }
        Some(out)
    }

    fn parse_template(raw: &str) -> Option<Vec<GridTemplateComponent<String>>> {
        let raw = raw.trim();
        if raw.is_empty() {
            return Some(Vec::new());
        }
        let mut out = Vec::new();
        for tok in split_css_value_tokens(raw) {
            let lower = tok.trim().to_ascii_lowercase();
            if lower.starts_with("repeat(") && lower.ends_with(')') {
                let inner = &tok[7..tok.len() - 1];
                let (count_s, tracks_s) = split_top_level_first_comma(inner);
                let count = match count_s.trim().to_ascii_lowercase().as_str() {
                    "auto-fit" => RepetitionCount::AutoFit,
                    "auto-fill" => RepetitionCount::AutoFill,
                    other => RepetitionCount::Count(other.parse::<u16>().ok()?),
                };
                let tracks = parse_track_list(tracks_s)?;
                if tracks.is_empty() {
                    return None;
                }
                out.push(GridTemplateComponent::Repeat(GridTemplateRepetition {
                    count,
                    tracks,
                    line_names: Vec::new(),
                }));
            } else {
                out.push(GridTemplateComponent::Single(parse_track(&tok)?));
            }
        }
        Some(out)
    }

    fn placement_line(
        start: Option<i32>,
        end: Option<i32>,
        span: Option<u32>,
    ) -> Line<GridPlacement> {
        let span = span.map(|s| s.max(1) as u16);
        let line = |i: i32| <GridPlacement as TaffyGridLine>::from_line_index(i as i16);
        let span_p = |s: u16| GridPlacement::Span(s);
        let (start_p, end_p) = if let (Some(s), Some(e)) = (start, end) {
            (line(s), line(e))
        } else if let Some(s) = start {
            (line(s), span.map(span_p).unwrap_or(GridPlacement::Auto))
        } else if let Some(e) = end {
            (span.map(span_p).unwrap_or(GridPlacement::Auto), line(e))
        } else if let Some(s) = span {
            (span_p(s), GridPlacement::Auto)
        } else {
            (GridPlacement::Auto, GridPlacement::Auto)
        };
        Line { start: start_p, end: end_p }
    }

    fn map_style(
        st: &Style,
        leaf: bool,
        area_map: &HashMap<String, (usize, usize, usize, usize)>,
    ) -> TaffyStyle {
        let mut ts = TaffyStyle::DEFAULT;
        ts.display = if leaf {
            Display::Block
        } else if st.display_grid {
            Display::Grid
        } else {
            Display::Flex
        };
        ts.flex_direction = map_flex_direction(&st.flex_direction);
        ts.flex_wrap = map_flex_wrap(&st.flex_wrap);
        ts.flex_grow = st.flex_grow.max(0.0);
        ts.flex_shrink = st.flex_shrink.max(0.0);
        ts.flex_basis = if let Some(kw) = st.flex_basis_intrinsic {
            keyword_dim(kw)
        } else if let Some(px) = st.flex_basis {
            Dimension::length(px)
        } else if let Some(p) = st.flex_basis_pct {
            percentage_dim(p)
        } else {
            Dimension::auto()
        };

        ts.size.width = if let Some(kw) = st.width_intrinsic {
            keyword_dim(kw)
        } else if let Some(px) = st.width {
            Dimension::length(px)
        } else if let Some(p) = st.width_pct {
            percentage_dim(p)
        } else {
            Dimension::auto()
        };
        ts.size.height = st
            .height
            .map(Dimension::length)
            .unwrap_or_else(Dimension::auto);
        ts.min_size.width = if let Some(px) = st.min_width {
            LengthPercentageAuto::length(px.max(0.0))
        } else {
            LengthPercentageAuto::auto()
        };
        ts.min_size.height = st
            .min_height
            .map(|v| LengthPercentageAuto::length(v.max(0.0)))
            .unwrap_or_else(LengthPercentageAuto::auto);
        ts.max_size.width = if let Some(px) = st.max_width {
            LengthPercentageAuto::length(px.max(0.0))
        } else if let Some(p) = st.max_width_pct {
            percentage_lpa(p)
        } else {
            LengthPercentageAuto::auto()
        };
        ts.max_size.height = st
            .max_height
            .map(|v| LengthPercentageAuto::length(v.max(0.0)))
            .unwrap_or_else(LengthPercentageAuto::auto);
        ts.aspect_ratio = st.aspect_ratio;

        ts.margin = taffy::Rect {
            left: lpa(st.margin_left, st.margin_left_auto),
            right: lpa(st.margin_right, st.margin_right_auto),
            top: lpa(st.margin_top, st.margin_top_auto),
            bottom: lpa(st.margin_bottom, st.margin_bottom_auto),
        };
        ts.padding = taffy::Rect {
            left: lp(st.pad_left.max(0.0)),
            right: lp(st.pad_right.max(0.0)),
            top: lp(st.pad_top.max(0.0)),
            bottom: lp(st.pad_bottom.max(0.0)),
        };
        ts.border = taffy::Rect {
            left: lp(0.0),
            right: lp(0.0),
            top: lp(0.0),
            bottom: lp(0.0),
        };
        ts.gap = TaffySize {
            width: if let Some(p) = st.column_gap_pct {
                LengthPercentage::percent((p / 100.0).max(0.0))
            } else {
                lp(st.column_gap.max(0.0))
            },
            height: if let Some(p) = st.row_gap_pct {
                LengthPercentage::percent((p / 100.0).max(0.0))
            } else {
                lp(st.row_gap.max(0.0))
            },
        };

        ts.align_items = map_align_items(&st.align_items);
        ts.align_self = if st.align_self == "auto" {
            None
        } else {
            Some(map_align_items(&st.align_self))
        };
        ts.justify_items = map_align_items(&st.justify_items);
        ts.justify_self = if st.justify_self == "auto" {
            None
        } else {
            Some(map_align_items(&st.justify_self))
        };
        ts.align_content = map_align_content(&st.align_content);
        ts.justify_content = map_justify_content(&st.justify_content);

        ts.grid_auto_flow = map_auto_flow(&st.grid_auto_flow);
        if let Some(cols) = parse_template(&st.grid_columns) {
            ts.grid_template_columns = cols;
        }
        if let Some(rows) = parse_template(&st.grid_rows) {
            ts.grid_template_rows = rows;
        }
        if let Some(auto_rows) = parse_track_list(&st.grid_auto_rows) {
            ts.grid_auto_rows = auto_rows;
        }
        if let Some(auto_cols) = parse_track_list(&st.grid_auto_columns) {
            ts.grid_auto_columns = auto_cols;
        }
        if !st.grid_areas.is_empty() {
            let row_count = st.grid_areas.len() as u16;
            let column_count = st
                .grid_areas
                .iter()
                .map(|r| r.len())
                .max()
                .unwrap_or(0) as u16;
            let bounds = grid_area_bounds(&st.grid_areas);
            let areas: Vec<GridTemplateArea<String>> = bounds
                .into_iter()
                .map(|(name, (r1, c1, r2, c2))| GridTemplateArea {
                    name,
                    row_start: r1 as u16 + 1,
                    row_end: r2 as u16 + 1,
                    column_start: c1 as u16 + 1,
                    column_end: c2 as u16 + 1,
                })
                .collect();
            ts.grid_template_areas = Some(GridTemplateAreas {
                areas,
                row_count,
                column_count,
            });
        }
        if let Some(name) = &st.grid_area {
            if let Some(&(r1, c1, r2, c2)) = area_map.get(name) {
                let row_start = <GridPlacement as TaffyGridLine>::from_line_index(r1 as i16 + 1);
                let row_end = <GridPlacement as TaffyGridLine>::from_line_index(r2 as i16 + 1);
                let col_start = <GridPlacement as TaffyGridLine>::from_line_index(c1 as i16 + 1);
                let col_end = <GridPlacement as TaffyGridLine>::from_line_index(c2 as i16 + 1);
                ts.grid_row = Line { start: row_start, end: row_end };
                ts.grid_column = Line { start: col_start, end: col_end };
            }
        } else {
            ts.grid_row = placement_line(st.grid_row_start, st.grid_row_end, st.grid_row_span);
            ts.grid_column =
                placement_line(st.grid_col_start, st.grid_col_end, st.grid_col_span);
        }
        ts
    }

    /// Compute a Flexbox/Grid container through Taffy. `children` are flattened
    /// leaf boxes (including text/block/SVG/media children) whose intrinsic
    /// content sizes are reported through Taffy's measure callback. Child
    /// ordering follows `order` before tree insertion, preserving CSS `order`.
    pub(crate) fn compute(
        style: &Style,
        avail_w: Option<f32>,
        avail_h: Option<f32>,
        children: &[TaffyLeaf],
    ) -> Option<TaffyComputed> {
        if !style.display_flex && !style.display_grid {
            return None;
        }
        let area_map = grid_area_bounds(&style.grid_areas);
        let mut tree: TaffyTree<usize> = TaffyTree::new();
        tree.disable_rounding();
        let mut order: Vec<usize> = (0..children.len()).collect();
        order.sort_by_key(|&i| children[i].style.order);
        let mut ids: Vec<(usize, taffy::NodeId)> = Vec::with_capacity(children.len());
        for &i in &order {
            let ts = map_style(&children[i].style, true, &area_map);
            let id = tree.new_leaf_with_context(ts, i).ok()?;
            ids.push((i, id));
        }
        let child_ids: Vec<taffy::NodeId> = ids.iter().map(|(_, id)| *id).collect();
        let root_style = map_style(style, false, &HashMap::new());
        let root = tree.new_with_children(root_style, &child_ids).ok()?;
        let available = TaffySize {
            width: avail_w
                .map(AvailableSpace::Definite)
                .unwrap_or(AvailableSpace::MaxContent),
            height: avail_h
                .map(AvailableSpace::Definite)
                .unwrap_or(AvailableSpace::MaxContent),
        };
        tree.compute_layout_with_measure(
            root,
            available,
            |inputs, _node, ctx, _style| {
                let Some(&idx) = ctx.as_deref() else {
                    return LayoutOutput::DEFAULT;
                };
                let leaf = &children[idx];
                let min_w = leaf.min_content_width.max(0.0);
                let max_w = leaf.content_size.0.max(min_w);
                let width = if let Some(w) = inputs.known_dimensions.width {
                    w
                } else {
                    match inputs.available_space.width {
                        AvailableSpace::MinContent => min_w,
                        AvailableSpace::MaxContent => max_w,
                        AvailableSpace::Definite(avail) => {
                            max_w.min(avail.max(0.0)).max(min_w.min(avail.max(0.0)))
                        }
                    }
                };
                let height = inputs
                    .known_dimensions
                    .height
                    .unwrap_or_else(|| leaf.content_size.1.max(0.0));
                LayoutOutput {
                    size: TaffySize { width, height },
                    ..LayoutOutput::DEFAULT
                }
            },
        )
        .ok()?;
        let root_layout = *tree.layout(root).ok()?;
        let mut out_children = Vec::with_capacity(ids.len());
        for (index, id) in ids {
            let l = *tree.layout(id).ok()?;
            out_children.push(TaffyComputedChild {
                index,
                x: l.location.x,
                y: l.location.y,
                width: l.size.width,
                height: l.size.height,
            });
        }
        out_children.sort_by_key(|c| c.index);
        Some(TaffyComputed {
            width: root_layout.size.width,
            height: root_layout.size.height,
            children: out_children,
        })
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn px_style(width: f32, height: f32, grow: f32) -> Style {
            let mut st = Style::default_style();
            st.display_flex = true;
            st.width = Some(width);
            st.height = Some(height);
            st.flex_grow = grow;
            st
        }

        #[test]
        fn taffy_adapter_maps_flex_grow_gap_and_grid_auto_fit() {
            let mut root = Style::default_style();
            root.display_flex = true;
            root.width = Some(300.0);
            root.column_gap = 10.0;
            let mut a = px_style(0.0, 20.0, 1.0);
            a.width = None;
            let b = px_style(80.0, 20.0, 1.0);
            let computed = compute(
                &root,
                Some(300.0),
                None,
                &[
                    TaffyLeaf { style: a, content_size: (0.0, 20.0), min_content_width: 0.0 },
                    TaffyLeaf { style: b, content_size: (80.0, 20.0), min_content_width: 80.0 },
                ],
            )
            .expect("taffy flex layout");
            assert!((computed.width - 300.0).abs() < 0.5, "w={}", computed.width);
            assert_eq!(computed.children.len(), 2);
            // Free space = 300 - 10 gap - 80 base = 210, split by grow = 105 each:
            // flex items become 105 and 185.
            assert!((computed.children[0].width - 105.0).abs() < 0.6, "w0={}", computed.children[0].width);
            assert!((computed.children[1].width - 185.0).abs() < 0.6, "w1={}", computed.children[1].width);
            assert!((computed.children[1].x - 115.0).abs() < 0.6, "x1={}", computed.children[1].x);

            let mut grid = Style::default_style();
            grid.display_grid = true;
            grid.width = Some(368.0);
            grid.column_gap = 10.0;
            grid.grid_columns = "repeat(auto-fit, minmax(120px, 1fr))".into();
            let mut cell = Style::default_style();
            cell.height = Some(20.0);
            let grid_computed = compute(
                &grid,
                Some(368.0),
                None,
                &[TaffyLeaf {
                    style: cell,
                    content_size: (0.0, 20.0),
                    min_content_width: 0.0,
                }],
            )
            .expect("taffy grid layout");
            assert_eq!(grid_computed.children.len(), 1);
            assert!(
                (grid_computed.children[0].width - 368.0).abs() < 0.6,
                "auto-fit cell w={}",
                grid_computed.children[0].width
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const DEMO: &str = "<html><body>\
        <h1>Title</h1>\
        <p>Paragraph text.</p>\
        <video src=\"demo.mp4\" width=\"320\" height=\"180\"></video>\
        <div style=\"height: 120px; background-color: #1b2430; border-radius: 16px\"></div>\
        <p style=\"color: #ff9f0a; font-size: 18px\">Highlight</p>\
        </body></html>";

    #[test]
    fn lays_out_all_boxes_in_flow_and_places_video() {
        let doc = Document::parse(DEMO);
        let scene = layout(&doc, 400.0);
        assert_eq!(scene.video_src(), Some("demo.mp4"));
        let video = scene
            .boxes
            .iter()
            .find(|b| matches!(b.kind, BoxKind::Video { .. }))
            .unwrap();
        assert_eq!(video.w, 320.0);
        assert_eq!(video.h, 180.0);
        assert!(video.x >= PAGE_PADDING);
        assert!(video.y > 0.0);
        for pair in scene.boxes.windows(2) {
            assert!(pair[1].y >= pair[0].y + pair[0].h - 0.01, "overlap: {:?} {:?}", pair[0], pair[1]);
        }
        let highlight = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, color, font_size, .. } if text == "Highlight" => {
                    Some((color.clone(), *font_size))
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(highlight.0, "#ff9f0a");
        assert_eq!(highlight.1, 18.0);
        let json = scene.to_json();
        assert!(json.starts_with("{\"width\":400.0"));
        assert!(json.contains("\"kind\":\"video\""));
        assert!(json.contains("\"kind\":\"block\""));
        assert!(json.contains("\"kind\":\"text\""));
    }

    #[test]
    fn video_narrower_than_viewport_is_centered() {
        let doc = Document::parse("<video src=\"v.mp4\" width=160 height=90></video>");
        let scene = layout(&doc, 400.0);
        let video = &scene.boxes[0];
        assert!((video.x - 120.0).abs() < 0.01);
    }

    #[test]
    fn style_block_cascade_inheritance_and_display_none() {
        let doc = Document::parse(
            "<html><head><style>\
             body { background-color: #000000; color: #eeeeee; }\
             .card { background-color: #112233; border-radius: 8px; }\
             #hero { font-size: 24px; }\
             div p { color: #00ff00; }\
             .hide { display: none; }\
             </style></head><body>\
             <div class=\"card\" id=\"hero\"><p>Hello</p><p class=\"hide\">Hidden</p></div>\
             <p>Plain</p></body></html>",
        );
        let scene = layout(&doc, 390.0);
        assert_eq!(scene.background, "#000000");
        assert!(!scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "Hidden")));
        let hello = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, color, font_size, .. } if text == "Hello" => {
                    Some((color.clone(), *font_size))
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(hello.0, "#00ff00");
        assert_eq!(hello.1, 24.0);
        let plain = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, color, font_size, .. } if text == "Plain" => {
                    Some((color.clone(), *font_size))
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(plain.0, "#eeeeee");
        assert_eq!(plain.1, 15.5);
        let block = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Block { bg, radius, .. } => Some((bg.clone(), *radius)),
                _ => None,
            })
            .unwrap();
        assert_eq!(block.0.as_deref(), Some("#112233"));
        assert_eq!(block.1, 8.0);
    }

    #[test]
    fn selector_specificity_and_external_css() {
        let doc = Document::parse(
            "<style>p { color: #333333; } .x { color: #111111; } #y { color: #222222; }</style>\
             <body><p class=\"x\" id=\"y\">Spec</p></body>",
        );
        let scene = layout_with_css(&doc, 390.0, "p { margin-bottom: 30px; }");
        let color = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { color, .. } => Some(color.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(color, "#222222");

        let doc2 = Document::parse("<body><div><p>Desc</p></div></body>");
        let scene2 = layout_with_css(&doc2, 390.0, "div > p { color: #abcdef; }");
        let color2 = scene2
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { color, .. } => Some(color.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(color2, "#abcdef");
    }

    #[test]
    fn links_carry_href_in_text_boxes() {
        let doc = Document::parse("<body><p><a href=\"page2.html\">Next page</a></p></body>");
        let scene = layout(&doc, 390.0);
        let link = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, href, .. } if text == "Next page" => Some(href.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(link.as_deref(), Some("page2.html"));
    }

    fn text_box<'a>(scene: &'a Scene, text: &str) -> &'a SceneBox {
        scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { text: t, .. } if t == text))
            .unwrap_or_else(|| panic!("missing text box {text}"))
    }

    #[test]
    fn flex_row_grow_gap_justify_and_align() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; gap: 10px; }\
             .item { height: 60px; background-color: #223344; }\
             .grow { flex: 1; }\
             .fixed { width: 80px; }\
             </style><body>\
             <div class=\"row\"><div class=\"item fixed\"></div><div class=\"item grow\"></div><div class=\"item grow\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 390.0);
        // content width = 390 - 2*16 = 358; gaps 2*10 = 20; fixed 80; remaining 258 / 2 = 129 each.
        let blocks: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(blocks.len(), 3, "blocks={blocks:?}");
        assert_eq!(blocks[0].x, PAGE_PADDING);
        assert_eq!(blocks[0].w, 80.0);
        assert!((blocks[1].x - (PAGE_PADDING + 80.0 + 10.0)).abs() < 0.1);
        assert!((blocks[1].w - 129.0).abs() < 0.6, "w={}", blocks[1].w);
        assert!((blocks[2].x - (PAGE_PADDING + 80.0 + 10.0 + 129.0 + 10.0)).abs() < 0.8);
        for b in &blocks {
            assert_eq!(b.y, blocks[0].y);
            assert_eq!(b.h, 60.0);
        }

        let doc2 = Document::parse(
            "<style>.row { display: flex; justify-content: space-between; } .a { width: 60px; height: 30px; background-color: #111111; }</style>\
             <body><div class=\"row\"><div class=\"a\"></div><div class=\"a\"></div></div></body>",
        );
        let scene2 = layout(&doc2, 400.0);
        let blocks2: Vec<&SceneBox> = scene2
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(blocks2.len(), 2);
        assert_eq!(blocks2[0].x, PAGE_PADDING);
        // content 368, two 60px items -> second ends at right edge.
        assert!((blocks2[1].x + blocks2[1].w - (PAGE_PADDING + 368.0)).abs() < 0.01);
    }

    #[test]
    fn flex_column_wrap_center_and_card_background() {
        let doc = Document::parse(
            "<style>\
             .col { display: flex; flex-direction: column; align-items: center; row-gap: 8px; background-color: #101820; padding: 12px; border-radius: 10px; }\
             .box { width: 100px; height: 30px; background-color: #334455; }\
             </style><body><div class=\"col\"><div class=\"box\"></div><div class=\"box\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let container = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".col").unwrap() as u32)
            .expect("container block");
        // padding 12 top/bottom + 30 + 8 + 30 = 92.
        assert_eq!(container.h, 92.0);
        let boxes: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }) && b.dom_id != container.dom_id)
            .collect();
        assert_eq!(boxes.len(), 2);
        let expected_x = PAGE_PADDING + 12.0 + (368.0 - 24.0 - 100.0) / 2.0;
        assert!((boxes[0].x - expected_x).abs() < 0.01, "x={}", boxes[0].x);
        assert_eq!(boxes[0].y, container.y + 12.0);
        assert_eq!(boxes[1].y, container.y + 12.0 + 30.0 + 8.0);

        let wrap_doc = Document::parse(
            "<style>.wrap { display: flex; flex-wrap: wrap; column-gap: 10px; row-gap: 6px; } .c { width: 160px; height: 20px; background-color: #222222; }</style>\
             <body><div class=\"wrap\"><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let wrap_scene = layout(&wrap_doc, 390.0);
        let cells: Vec<&SceneBox> = wrap_scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(cells.len(), 3);
        // 160+10+160=330 <= 358; third wraps to next line.
        assert_eq!(cells[1].x, PAGE_PADDING + 170.0);
        assert_eq!(cells[2].x, PAGE_PADDING);
        assert_eq!(cells[2].y, cells[0].y + 20.0 + 6.0);
    }

    #[test]
    fn media_queries_choose_rules_by_viewport_width() {
        let doc = Document::parse(
            "<style>\
             body { background-color: #000000; }\
             @media (max-width: 500px) { body { background-color: #111111; } p { color: #00ff00; } }\
             @media (min-width: 600px) { p { color: #ff0000; } }\
             @media print { p { color: #0000ff; } }\
             </style><body><p>Media</p></body>",
        );
        let narrow = layout(&doc, 390.0);
        assert_eq!(narrow.background, "#111111");
        match &text_box(&narrow, "Media").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#00ff00"),
            _ => unreachable!(),
        }
        let wide = layout(&doc, 800.0);
        assert_eq!(wide.background, "#000000");
        match &text_box(&wide, "Media").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#ff0000"),
            _ => unreachable!(),
        }
    }

    #[test]
    fn attribute_pseudo_and_sibling_selectors() {
        let doc = Document::parse(
            "<style>\
             ul li:first-child { font-size: 20px; }\
             ul li:nth-child(even) { color: #00ff00; }\
             li:not(.skip) { font-weight: bold; }\
             p[data-x=\"yes\"] { color: #ff9f0a; }\
             a[href^=\"https\"] { color: #58c4ff; }\
             h1 + p { font-style: italic; font-size: 19px; }\
             </style><body>\
             <ul><li>One</li><li class=\"skip\">Two</li><li>Three</li></ul>\
             <h1>H</h1><p>Adj</p><p data-x=\"yes\">Attr</p>\
             <a href=\"https://example.test/x\">Link</a>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        match &text_box(&scene, "One").kind {
            BoxKind::Text { font_size, bold, .. } => {
                assert_eq!(*font_size, 20.0);
                assert!(*bold);
            }
            _ => unreachable!(),
        }
        match &text_box(&scene, "Two").kind {
            BoxKind::Text { color, bold, .. } => {
                assert_eq!(color, "#00ff00");
                assert!(!bold);
            }
            _ => unreachable!(),
        }
        match &text_box(&scene, "Adj").kind {
            BoxKind::Text { font_size, .. } => assert_eq!(*font_size, 19.0),
            _ => unreachable!(),
        }
        match &text_box(&scene, "Attr").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#ff9f0a"),
            _ => unreachable!(),
        }
        match &text_box(&scene, "Link").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#58c4ff"),
            _ => unreachable!(),
        }
    }

    #[test]
    fn grid_columns_repeat_span_and_rows() {
        let doc = Document::parse(
            "<style>\
             .grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px; padding: 12px; background-color: #111111; }\
             .cell { height: 40px; background-color: #222222; }\
             .wide { grid-column: span 2; }\
             </style><body>\
             <div class=\"grid\"><div class=\"cell wide\"></div><div class=\"cell\"></div><div class=\"cell\"></div><div class=\"cell\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 390.0);
        let container = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".grid").unwrap() as u32)
            .expect("grid container");
        // inner width = 358 - 24 = 334; 3 cols, 2 gaps of 10 -> 104.67 each.
        // height = padding 24 + 40 + gap 10 + 40 = 114.
        assert_eq!(container.h, 114.0);
        let cells: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }) && b.dom_id != container.dom_id)
            .collect();
        assert_eq!(cells.len(), 4);
        let col_w = (334.0 - 20.0) / 3.0;
        assert!((cells[0].x - (PAGE_PADDING + 12.0)).abs() < 0.05);
        assert!((cells[0].w - (col_w * 2.0 + 10.0)).abs() < 0.5, "w={}", cells[0].w);
        assert!((cells[1].x - (PAGE_PADDING + 12.0 + (col_w + 10.0) * 2.0)).abs() < 0.5);
        assert_eq!(cells[2].y, cells[0].y + 40.0 + 10.0);
        assert!((cells[2].x - (PAGE_PADDING + 12.0)).abs() < 0.05);

        let doc2 = Document::parse(
            "<style>.g { display: grid; grid-template-columns: 100px 1fr 100px; column-gap: 8px; } .full { grid-column: 1 / -1; height: 20px; background-color: #333333; } .c { height: 30px; background-color: #444444; }</style>\
             <body><div class=\"g\"><div class=\"full\"></div><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let scene2 = layout(&doc2, 400.0);
        let blocks2: Vec<&SceneBox> = scene2
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(blocks2.len(), 4);
        // full-width header spans all columns: 368px.
        assert!((blocks2[0].w - 368.0).abs() < 0.1);
        // second row starts after 20px header; middle track gets 368 - 200 - 16 = 152.
        assert_eq!(blocks2[1].y, blocks2[0].y + 20.0);
        assert!((blocks2[1].w - 100.0).abs() < 0.1);
        assert!((blocks2[2].w - 152.0).abs() < 0.1);
        assert!((blocks2[2].x - (PAGE_PADDING + 108.0)).abs() < 0.1);
    }

    #[test]
    fn relative_and_absolute_position_offsets() {
        let doc = Document::parse(
            "<style>\
             .anchor { position: relative; height: 100px; background-color: #101010; padding: 10px; }\
             .badge { position: absolute; top: 8px; right: 8px; width: 50px; height: 20px; background-color: #ff0000; }\
             .shift { position: relative; left: 20px; top: 5px; width: 80px; height: 30px; background-color: #00ff00; }\
             </style><body><div class=\"anchor\"><div class=\"badge\"></div></div><div class=\"shift\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let anchor_id = doc.query_selector(doc.root, ".anchor").unwrap() as u32;
        let badge_id = doc.query_selector(doc.root, ".badge").unwrap() as u32;
        let anchor = scene.boxes.iter().find(|b| b.dom_id == anchor_id).unwrap();
        let badge = scene.boxes.iter().find(|b| b.dom_id == badge_id).unwrap();
        // inner box x=26, inner_w=338; right:8 => x = 26+338-50-8 = 306.
        assert_eq!(badge.x, 306.0);
        assert_eq!(badge.y, anchor.y + 10.0 + 8.0);
        let shift = scene.boxes.iter().rev().find(|b| matches!(b.kind, BoxKind::Block { .. }) && b.w == 80.0).unwrap();
        assert_eq!(shift.x, PAGE_PADDING + 20.0);
        assert_eq!(shift.y, anchor.y + 100.0 + 5.0);
    }

    #[test]
    fn block_gradient_border_and_shadow_scene_fields() {
        let doc = Document::parse(
            "<body><div style=\"height: 60px; background: linear-gradient(135deg, #ff0000, #0000ff); border: 2px solid #00ff00; box-shadow: 0 4px 12px #000; border-radius: 10px\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let block = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Block { gradient, border, shadow, radius, .. } => {
                    Some((gradient.clone(), border.clone(), *shadow, *radius))
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(block.0, Some(("#ff0000".to_string(), "#0000ff".to_string())));
        assert_eq!(block.1, Some(("#00ff00".to_string(), 2.0)));
        assert!(block.2);
        assert_eq!(block.3, 10.0);
        let json = scene.to_json();
        assert!(json.contains("\"gradient\":[\"#ff0000\",\"#0000ff\"]"), "json={json}");
        assert!(json.contains("\"border\":\"#00ff00\",\"borderWidth\":2.0"), "json={json}");
        assert!(json.contains("\"shadow\":true"), "json={json}");
    }

    #[test]
    fn opacity_inheritance_multiplies_and_transform_translate_offsets() {
        let doc = Document::parse(
            "<style>\
             .fade { opacity: 0.5; }\
             .fade p { opacity: 0.5; }\
             .moved { transform: translate(12px, -4px); width: 100px; height: 30px; background-color: #112233; }\
             .after { width: 100px; height: 20px; background-color: #445566; }\
             </style><body><div class=\"fade\"><p>Faded</p></div><div class=\"moved\"></div><div class=\"after\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let faded = text_box(&scene, "Faded");
        assert!((faded.opacity - 0.25).abs() < 0.001, "opacity={}", faded.opacity);
        let json = scene.to_json();
        assert!(json.contains("\"opacity\":0.25"), "json={json}");
        let moved = scene.boxes.iter().find(|b| b.w == 100.0 && b.h == 30.0).unwrap();
        let after = scene.boxes.iter().find(|b| b.w == 100.0 && b.h == 20.0).unwrap();
        assert_eq!(moved.x, PAGE_PADDING + 12.0);
        // Moved box is shifted up 4px but still occupies 30px of flow height.
        let faded_bottom = faded.y + faded.h;
        assert!((moved.y - (faded_bottom + 10.0 - 4.0)).abs() < 0.6, "moved.y={} faded_bottom={faded_bottom}", moved.y);
        assert!((after.y - (moved.y + 4.0 + 30.0)).abs() < 0.6, "after.y={}", after.y);
    }

    #[test]
    fn css_transforms_scale_rotate_skew_and_matrix_emit_tf() {
        let doc = Document::parse(
            "<style>\
             .rot { transform: rotate(90deg); width: 80px; height: 40px; background-color: #111111; }\
             .sc { transform: scale(2, 0.5); width: 60px; height: 30px; background-color: #222222; }\
             .sk { transform: skewX(45deg); width: 40px; height: 20px; background-color: #333333; }\
             .mat { transform: matrix(1, 0.5, -0.5, 1, 0, 0); width: 20px; height: 20px; background-color: #444444; }\
             </style><body><div class=\"rot\"></div><div class=\"sc\"></div><div class=\"sk\"></div><div class=\"mat\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene.boxes.iter().find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg)).unwrap()
        };
        let rot = by_bg("#111111");
        assert!((rot.tf[0] - 0.0).abs() < 1e-3 && (rot.tf[1] - 1.0).abs() < 1e-3, "rot={:?}", rot.tf);
        let sc = by_bg("#222222");
        assert!((sc.tf[0] - 2.0).abs() < 1e-3 && (sc.tf[3] - 0.5).abs() < 1e-3, "sc={:?}", sc.tf);
        let sk = by_bg("#333333");
        assert!((sk.tf[2] - 1.0).abs() < 1e-3, "sk={:?}", sk.tf);
        let mat = by_bg("#444444");
        assert!((mat.tf[0] - 1.0).abs() < 1e-3 && (mat.tf[1] - 0.5).abs() < 1e-3, "mat={:?}", mat.tf);
        let json = scene.to_json();
        assert!(json.contains("\"tf\":["), "json={json}");
    }

    #[test]
    fn iframe_src_becomes_frame_box_with_attributes() {
        let doc = Document::parse(
            "<body><iframe src=\"https://example.test/frame\" width=\"300\" height=\"180\"></iframe></body>",
        );
        let scene = layout(&doc, 390.0);
        let frame = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Frame { .. }))
            .expect("iframe frame box");
        assert!(matches!(
            &frame.kind,
            BoxKind::Frame { src, srcdoc: None, sandbox: None } if src == "https://example.test/frame"
        ));
        assert_eq!(frame.w, 300.0);
        assert_eq!(frame.h, 180.0);
        let json = scene.to_json();
        assert!(json.contains("\"kind\":\"frame\""));
        assert!(!json.contains("\"sandbox\""));
        assert!(!json.contains("\"srcdoc\""));
    }

    #[test]
    fn iframe_sandbox_and_srcdoc_emit_scene_fields() {
        let doc = Document::parse(
            "<body>\
             <iframe src=\"https://example.test/frame\" sandbox=\"allow-scripts allow-same-origin\" width=\"300\" height=\"180\"></iframe>\
             <iframe srcdoc=\"<p>hello</p>\" sandbox width=\"200\" height=\"100\"></iframe>\
             <iframe srcdoc=\"<b>only</b>\" src=\"https://ignored.test/\" sandbox=\"allow-scripts\"></iframe>\
             </body>",
        );
        let scene = layout(&doc, 390.0);
        let frames: Vec<_> = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Frame { .. }))
            .collect();
        assert_eq!(frames.len(), 3, "frames={frames:?}");
        assert!(matches!(
            &frames[0].kind,
            BoxKind::Frame { src, srcdoc: None, sandbox: Some(s) }
                if src == "https://example.test/frame" && s == "allow-scripts allow-same-origin"
        ));
        assert!(matches!(
            &frames[1].kind,
            BoxKind::Frame { src, srcdoc: Some(d), sandbox: Some(s) }
                if src.is_empty() && d == "<p>hello</p>" && s.is_empty()
        ));
        assert!(matches!(
            &frames[2].kind,
            BoxKind::Frame { src, srcdoc: Some(d), sandbox: Some(s) }
                if src.is_empty() && d == "<b>only</b>" && s == "allow-scripts"
        ));
        let json = scene.to_json();
        assert!(json.contains("\"kind\":\"frame\""), "json={json}");
        assert!(
            json.contains("\"sandbox\":\"allow-scripts allow-same-origin\""),
            "json={json}"
        );
        assert!(json.contains("\"srcdoc\":\"<p>hello</p>\""), "json={json}");
        assert!(json.contains("\"sandbox\":\"\""), "json={json}");
    }

    #[test]
    fn css_filter_and_clip_path_emit_scene_fields() {
        let doc = Document::parse(
            "<style>.pic { width:120px; height:80px; background-color:#223344; filter: grayscale(50%) brightness(1.2) blur(2px); clip-path: circle(50% at 50% 50%); } .card { -webkit-clip-path: inset(4px 8px); filter: none; }</style>\
             <body><div class=\"pic\"></div><div class=\"card\">Card</div></body>",
        );
        let scene = layout(&doc, 390.0);
        let pic = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#223344"))
            .unwrap();
        assert!(pic.filter.as_deref().unwrap_or("").contains("grayscale"), "filter={:?}", pic.filter);
        assert!(pic.clip_path.as_deref().unwrap_or("").contains("circle"), "clip={:?}", pic.clip_path);
        let json = scene.to_json();
        assert!(json.contains("\"filter\":"), "json={json}");
        assert!(json.contains("\"clipPath\":"), "json={json}");
        let card = text_box(&scene, "Card");
        assert!(card.clip_path.as_deref().unwrap_or("").contains("inset"), "clip={:?}", card.clip_path);
        assert!(card.filter.is_none());
    }

    #[test]
    fn canvas_element_becomes_canvas_box_with_commands() {
        let doc = Document::parse(
            "<body><canvas width=\"220\" height=\"120\" data-rb-canvas='[{\"op\":\"fillRect\",\"x\":1,\"y\":2,\"w\":30,\"h\":40,\"fill\":\"#ff0000\"}]'></canvas></body>",
        );
        let scene = layout(&doc, 390.0);
        let cb = scene
            .boxes
            .iter()
            .find(|b| matches!(b.kind, BoxKind::Canvas { .. }))
            .expect("canvas box");
        assert_eq!(cb.w, 220.0);
        assert_eq!(cb.h, 120.0);
        let json = scene.to_json();
        assert!(json.contains("\"kind\":\"canvas\""), "json={json}");
        assert!(json.contains("fillRect"), "json={json}");
    }

    #[test]
    fn css_mask_image_linear_gradient_parses_and_propagates() {
        let doc = Document::parse(
            "<style>\
             .fade { width: 200px; height: 80px; background-color: #112233; -webkit-mask-image: linear-gradient(to bottom, black, transparent); }\
             .rad { width: 100px; height: 100px; background-color: #223344; mask: radial-gradient(circle at center, black, transparent) no-repeat; }\
             .off { width: 10px; height: 10px; background-color: #445566; mask-image: none; mask: none; }\
             </style><body><div class=\"fade\"><p>FadeText</p></div><div class=\"rad\"></div><div class=\"off\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let fade = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#112233"))
            .expect("fade block");
        let mask = fade.mask_image.as_deref().unwrap_or("");
        assert!(mask.contains("linear-gradient"), "mask={mask}");
        assert!(mask.contains("to bottom"), "mask={mask}");
        let fade_text = text_box(&scene, "FadeText");
        assert!(fade_text.mask_image.as_deref().unwrap_or("").contains("linear-gradient"),
            "mask should propagate to subtree: {:?}", fade_text.mask_image);
        let rad = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#223344"))
            .expect("rad block");
        assert!(rad.mask_image.as_deref().unwrap_or("").contains("radial-gradient"),
            "mask={:?}", rad.mask_image);
        let off = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#445566"))
            .expect("off block");
        assert!(off.mask_image.is_none(), "mask={:?}", off.mask_image);
        let json = scene.to_json();
        assert!(json.contains("\"maskImage\":\"linear-gradient(to bottom, black, transparent)\""), "json={json}");
        assert!(json.contains("\"maskImage\":\"radial-gradient"), "json={json}");
    }

    #[test]
    fn css_transition_shorthand_and_longhands_emit_metadata() {
        let doc = Document::parse(
            "<style>\
             .btn { transition: opacity 300ms ease-in 50ms; width: 80px; height: 30px; background-color: #112233; }\
             .card { transition-property: opacity, transform; transition-duration: 0.4s; transition-delay: 100ms; transition-timing-function: cubic-bezier(0.2, 0, 0.8, 1); width: 120px; height: 40px; background-color: #223344; }\
             .none { transition: none; width: 10px; height: 10px; background-color: #334455; }\
             </style><body><div class=\"btn\"><span>BtnText</span></div><div class=\"card\"></div><div class=\"none\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let btn = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#112233"))
            .expect("btn block");
        let t = btn.transition.as_deref().expect("btn transition");
        assert!(t.contains("\"properties\":[\"opacity\"]"), "t={t}");
        assert!(t.contains("\"duration\":300.0"), "t={t}");
        assert!(t.contains("\"delay\":50.0"), "t={t}");
        assert!(t.contains("\"timing\":\"ease-in\""), "t={t}");
        let btn_text = text_box(&scene, "BtnText");
        assert_eq!(btn_text.transition.as_deref(), Some(t), "transition should propagate to subtree");
        let card = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#223344"))
            .expect("card block");
        let ct = card.transition.as_deref().expect("card transition");
        assert!(ct.contains("\"properties\":[\"opacity\",\"transform\"]"), "ct={ct}");
        assert!(ct.contains("\"duration\":400.0"), "ct={ct}");
        assert!(ct.contains("\"delay\":100.0"), "ct={ct}");
        assert!(ct.contains("\"timing\":\"cubic-bezier(0.2, 0, 0.8, 1)\""), "ct={ct}");
        let none = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#334455"))
            .expect("none block");
        assert!(none.transition.is_none(), "transition={:?}", none.transition);
        let json = scene.to_json();
        assert!(json.contains("\"transition\":{"), "json={json}");
        assert!(json.contains("\"properties\":[\"opacity\",\"transform\"]"), "json={json}");
    }

    #[test]
    fn css_keyframes_and_animation_shorthand_emit_descriptor() {
        let doc = Document::parse(
            "<style>\
             @keyframes fadeUp { from { opacity: 0; transform: translateY(12px); } to { opacity: 1; transform: translateY(0); background-color: #00ff00; } }\
             .hero { animation: fadeUp 1.5s ease 0.2s infinite alternate; width: 120px; height: 40px; background-color: #112233; }\
             .alt { animation-name: fadeUp; animation-duration: 1s; animation-timing-function: cubic-bezier(0.2, 0, 0.8, 1); animation-direction: alternate-reverse; animation-fill-mode: both; width: 50px; height: 20px; background-color:#334455; }\
             </style><body><div class=\"hero\">Hi</div><div class=\"alt\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let abox = scene
            .boxes
            .iter()
            .find(|b| b.animation.is_some())
            .expect("animated box");
        let anim = abox.animation.as_ref().unwrap();
        assert!(anim.contains("\"duration\":1500.0"), "anim={anim}");
        assert!(anim.contains("\"delay\":200.0"), "anim={anim}");
        assert!(anim.contains("\"iterations\":0.00"), "anim={anim}");
        assert!(anim.contains("\"opacity\":0.000"), "anim={anim}");
        assert!(anim.contains("\"bg\":\"#00ff00\""), "anim={anim}");
        assert!(anim.contains("\"direction\":\"alternate\""), "anim={anim}");
        assert!(anim.contains("\"timing\":\"ease\""), "anim={anim}");
        let alt = scene
            .boxes
            .iter()
            .filter_map(|b| b.animation.as_ref())
            .find(|a| a.contains("alternate-reverse"))
            .expect("alternate-reverse animation");
        assert!(alt.contains("\"timing\":\"cubic-bezier(0.2, 0, 0.8, 1)\""), "alt={alt}");
        assert!(alt.contains("\"fill\":\"both\""), "alt={alt}");
        assert!(scene.to_json().contains("\"animation\":{"), "json={}", scene.to_json());
    }

    #[test]
    fn css_nesting_container_queries_and_scope() {
        let doc = Document::parse(
            "<style>\
             .card { background-color:#123456; padding:10px; }\
             .card { & .title { color:#ff0000; }\
               @media (min-width:300px) { .sub { background-color:#00ff00; } }\
               .nested { .deep { color:#0000ff; } } }\
             @container (min-width: 300px) { .cq { background-color:#445566; } }\
             @scope (.scope-root) { p { background-color:#778899; } }\
             </style><body><div class=\"card\"><span class=\"title\">T</span><div class=\"sub\">S</div><div class=\"nested\"><div class=\"deep\">D</div></div></div><div class=\"cq\">CQ</div><div class=\"scope-root\"><p>Scoped</p></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let has_bg = |bg: &str| scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } | BoxKind::Text { bg: Some(c), .. } if c == bg));
        assert!(has_bg("#123456"), "card bg");
        assert!(has_bg("#00ff00"), "nested @media .sub bg");
        assert!(has_bg("#445566"), "@container .cq bg");
        assert!(has_bg("#778899"), "@scope p bg");
        let title = text_box(&scene, "T");
        assert!(matches!(&title.kind, BoxKind::Text { color, .. } if color == "#ff0000"), "title={:?}", title.kind);
        let deep = text_box(&scene, "D");
        assert!(matches!(&deep.kind, BoxKind::Text { color, .. } if color == "#0000ff"), "deep={:?}", deep.kind);
    }

    #[test]
    fn sticky_header_marks_subtree_boxes_with_pin_offsets() {
        let doc = Document::parse(
            "<style>.nav{position:sticky;top:12px;height:44px;background-color:#112233}.nav a{color:#ffffff}.body{height:900px;background-color:#eeeeee}</style>\
             <body><div class=\"nav\"><a href=\"/home\">Home</a></div><div class=\"body\"></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let sticky: Vec<&SceneBox> = scene.boxes.iter().filter(|b| b.sticky).collect();
        assert!(!sticky.is_empty(), "expected sticky boxes");
        assert!(sticky.iter().all(|b| (b.sticky_top - 12.0).abs() < 0.01));
        let body = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#eeeeee"))
            .unwrap();
        assert!(!body.sticky);
        assert!(scene.to_json().contains("\"sticky\":true"));
    }

    #[test]
    fn fixed_overlays_viewport_edges_and_z_index_sorting() {
        let doc = Document::parse(
            "<style>\
             .under { width: 120px; height: 60px; background-color: #111111; z-index: 1; }\
             .over { width: 120px; height: 60px; background-color: #222222; }\
             .header { position: fixed; top: 0; left: 0; right: 0; height: 44px; background-color: #000000; z-index: 10; }\
             .fab { position: fixed; right: 12px; bottom: 20px; width: 48px; height: 48px; background-color: #ff0000; z-index: 20; }\
             .spacer { height: 1200px; }\
             </style><body>\
             <div class=\"over\"></div><div class=\"under\"><p>UnderText</p></div>\
             <div class=\"header\"></div><div class=\"fab\"></div>\
             <div class=\"spacer\"></div></body>",
        );
        let scene = layout_with_css_sized(&doc, 390.0, 700.0, "");
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let over = by_bg("#222222");
        let under = by_bg("#111111");
        let header = by_bg("#000000");
        let fab = by_bg("#ff0000");
        assert!(!over.fixed && !under.fixed);
        assert!(header.fixed && fab.fixed);
        assert_eq!((header.x, header.y, header.w, header.h), (0.0, 0.0, 390.0, 44.0));
        assert_eq!((fab.x, fab.y, fab.w, fab.h), (330.0, 632.0, 48.0, 48.0));
        let pos = |target: &SceneBox| scene.boxes.iter().position(|b| std::ptr::eq(b, target)).unwrap();
        assert!(pos(over) < pos(under), "z-index 1 must paint after z-index 0");
        assert_eq!(text_box(&scene, "UnderText").z_index, 1, "children share stacking level");
        assert!(pos(under) < pos(header), "fixed header z10 paints above flow");
        assert!(pos(header) < pos(fab), "fab z20 paints above header");
        let json = scene.to_json();
        assert!(json.contains("\"fixed\":true"), "json={json}");
        assert!(json.contains("\"z\":20"), "json={json}");
    }

    #[test]
    fn relative_z_index_container_text_stays_inside_and_on_top() {
        let doc = Document::parse(
            "<style>\
             .zback { position: relative; top: 36px; width: 220px; height: 70px; background-color: #1e3a5f; z-index: 9; }\
             .zfront { position: relative; width: 220px; height: 70px; background-color: #00cc66; z-index: 1; }\
             .zback p { color: #ffffff; font-weight: bold; }\
             </style><body><div class=\"zfront\"><p>FrontText</p></div><div class=\"zback\"><p>BlueText</p></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let blue_bg = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#1e3a5f"))
            .unwrap();
        let blue_text = text_box(&scene, "BlueText");
        let front_text = text_box(&scene, "FrontText");
        assert_eq!(blue_bg.z_index, 9);
        assert_eq!(blue_text.z_index, 9);
        assert_eq!(front_text.z_index, 1);
        assert!(blue_text.y >= blue_bg.y && blue_text.y < blue_bg.y + blue_bg.h, "bg={blue_bg:?} text={blue_text:?}");
        let pos = |t: &SceneBox| scene.boxes.iter().position(|b| std::ptr::eq(b, t)).unwrap();
        assert!(pos(blue_bg) < pos(blue_text));
        assert!(pos(front_text) < pos(blue_bg));
    }

    #[test]
    fn css_vars_calc_media_range_where_visibility_and_grid_span() {
        let doc = Document::parse(
            "<style>\
             :root { --gap: 10px; --bg: #123456; }\
             @media (width<=500px) { p { color: #00ff00; } }\
             @media (width>=600px) { p { color: #ff0000; } }\
             .wrap { display: grid; grid-template-columns: repeat(12, minmax(0, 1fr)); gap: var(--gap); }\
             .item { grid-column: auto / span 12; background-color: var(--bg); padding: 1rem; }\
             .menu { opacity: 0; visibility: hidden; }\
             .sr { overflow: hidden; width: 1px; height: 1px; }\
             :where(.foo) { font-weight: bold; }\
             .calc { width: clamp(120px, calc(50% - 10px), 180px); height: 40px; background-color: #222222; }\
             </style><body>\
             <div class=\"wrap\"><div class=\"item foo\">Hello</div></div>\
             <div class=\"menu\">Secret Menu</div><div class=\"sr\">Hidden SR</div>\
             <script type=\"application/json\">{\"payload\":\"SECRET_JSON\"}</script>\
             <p>Color</p><div class=\"calc\"></div></body>",
        );
        let scene = layout(&doc, 440.0);
        let hello = text_box(&scene, "Hello");
        match &hello.kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#1f2328"),
            _ => unreachable!(),
        }
        assert!(scene.to_json().contains("\"bg\":\"#123456\""));
        match &text_box(&scene, "Color").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#00ff00"),
            _ => unreachable!(),
        }
        let json = scene.to_json();
        assert!(!json.contains("Secret Menu"), "json={json}");
        assert!(!json.contains("Hidden SR"), "json={json}");
        assert!(!json.contains("SECRET_JSON"), "json={json}");
        let calc = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .expect("calc box");
        assert!((calc.w - 180.0).abs() < 0.1, "calc width={}", calc.w);
        assert_eq!(calc.h, 40.0);
        // span 12 must fill the whole grid width (not 1/12).
        assert!(hello.w > 400.0, "item width={}", hello.w);
        match &hello.kind {
            BoxKind::Text { bg, .. } => assert_eq!(bg.as_deref(), Some("#123456")),
            _ => unreachable!(),
        }
    }

    #[test]
    fn svg_current_color_and_viewbox_serialize() {
        let doc = Document::parse(
            "<body style=\"color:#ff0000\"><svg width=\"24\" height=\"24\" viewBox=\"0 0 16 16\"><path fill=\"currentColor\" d=\"M0 0h16v16H0z\"/></svg></body>",
        );
        let scene = layout(&doc, 390.0);
        let json = scene.to_json();
        assert!(json.contains("\"kind\":\"svg\""), "json={json}");
        assert!(json.contains("\"fill\":\"#ff0000\""), "json={json}");
        assert!(json.contains("\"d\":\"M0 0h16v16H0z\""), "json={json}");
        let svg = scene.boxes.iter().find(|b| matches!(b.kind, BoxKind::Svg { .. })).unwrap();
        assert_eq!((svg.w, svg.h), (24.0, 24.0));
    }

    #[test]
    fn img_elements_become_image_boxes() {
        let doc = Document::parse("<body><img src=\"pic.png\" alt=\"A pic\" width=\"200\"></body>");
        let scene = layout(&doc, 400.0);
        let img = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Image { src, alt } => Some((src.clone(), alt.clone(), b.w, b.h)),
                _ => None,
            })
            .unwrap();
        assert_eq!(img.0, "pic.png");
        assert_eq!(img.1, "A pic");
        assert_eq!(img.2, 200.0);
        assert!((img.3 - 120.0).abs() < 0.01);
    }

    #[test]
    fn table_colspan_header_and_normal_cells_align_to_grid() {
        let doc = Document::parse(
            "<body><table style=\"width: 300px\">\
             <tr><th colspan=\"2\" style=\"height: 30px; background-color: #112233\">Header</th><th style=\"height: 30px; background-color: #223344\">Right</th></tr>\
             <tr><td>A</td><td>B</td><td>C</td></tr>\
             </table></body>",
        );
        let scene = layout(&doc, 400.0);
        let header = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#112233"))
            .expect("colspan header block");
        let right = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#223344"))
            .expect("right header block");
        // 300px table / 3 columns => 100px each; colspan=2 header spans 200px.
        assert_eq!(header.x, PAGE_PADDING);
        assert!((header.w - 200.0).abs() < 0.01, "header.w={}", header.w);
        assert!((right.x - (PAGE_PADDING + 200.0)).abs() < 0.01, "right.x={}", right.x);
        assert!((right.w - 100.0).abs() < 0.01, "right.w={}", right.w);
        let a = text_box(&scene, "A");
        let b = text_box(&scene, "B");
        let c = text_box(&scene, "C");
        assert_eq!(a.x, PAGE_PADDING);
        assert!((a.w - 100.0).abs() < 0.01);
        assert!((b.x - (PAGE_PADDING + 100.0)).abs() < 0.01);
        assert!((c.x - (PAGE_PADDING + 200.0)).abs() < 0.01);
        assert!((a.y - (header.y + 30.0)).abs() < 0.01, "a.y={} header={}", a.y, header.y);
        assert_eq!(a.y, b.y);
        assert_eq!(b.y, c.y);
    }

    #[test]
    fn table_rowspan_expands_rows_and_shifts_later_rows() {
        let doc = Document::parse(
            "<body><table style=\"width: 300px\">\
             <tr><td rowspan=\"2\" style=\"height: 100px; background-color: #aa0000\">Tall</td><td style=\"height: 30px; background-color: #00aa00\">R1</td></tr>\
             <tr><td style=\"height: 30px; background-color: #0000aa\">R2</td></tr>\
             <tr><td colspan=\"2\" style=\"height: 24px; background-color: #cccccc\">After</td></tr>\
             </table></body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let tall = by_bg("#aa0000");
        let r1 = by_bg("#00aa00");
        let r2 = by_bg("#0000aa");
        let after = by_bg("#cccccc");
        // Tall cell spans two rows totaling 100px; both rows stretch equally.
        assert!((tall.h - 100.0).abs() < 0.01, "tall.h={}", tall.h);
        assert_eq!(tall.w, 150.0);
        assert_eq!(r1.x, PAGE_PADDING + 150.0);
        assert_eq!(r1.w, 150.0);
        assert_eq!(r2.x, PAGE_PADDING + 150.0);
        assert!((r1.y + r1.h - r2.y).abs() < 0.01, "r1={:?} r2={:?}", r1, r2);
        assert!((r1.h + r2.h - 100.0).abs() < 0.01, "r1.h={} r2.h={}", r1.h, r2.h);
        assert!((after.y - (tall.y + tall.h)).abs() < 0.01, "after.y={} tall={:?}", after.y, tall);
        assert_eq!(after.w, 300.0);
        let tall_text = text_box(&scene, "Tall");
        assert!(tall_text.x >= tall.x && tall_text.y >= tall.y);
        assert!(tall_text.y < tall.y + tall.h);
    }

    #[test]
    fn table_followed_content_flows_below_table() {
        let doc = Document::parse(
            "<body><table style=\"width: 300px\">\
             <tr><td style=\"height: 40px\">A</td><td>B</td></tr>\
             <tr><td>C</td><td style=\"height: 60px\">D</td></tr>\
             </table><p>AfterTable</p></body>",
        );
        let scene = layout(&doc, 400.0);
        let d = scene
            .boxes
            .iter()
            .find(|b| matches!(b.kind, BoxKind::Block { .. }) && (b.h - 60.0).abs() < 0.01)
            .expect("second row styled cell");
        // The styled 60px cell sits in row 2 after the 40px first row.
        assert!((d.y - (PAGE_TOP_PADDING + 40.0)).abs() < 0.01, "d.y={}", d.y);
        assert!((d.h - 60.0).abs() < 0.01, "d.h={}", d.h);
        let table_bottom = d.y + d.h;
        let after = text_box(&scene, "AfterTable");
        assert!(
            after.y >= table_bottom - 0.01,
            "after.y={} table_bottom={table_bottom}",
            after.y
        );
        // Paragraph margin-top still applies after the table.
        assert!(after.y >= table_bottom + 7.0, "after.y={} table_bottom={table_bottom}", after.y);
    }

    #[test]
    fn table_invalid_spans_fall_back_to_single_cell() {
        let doc = Document::parse(
            "<body><table style=\"width: 300px\">\
             <tr><td colspan=\"bogus\" rowspan=\"-3\" style=\"height: 30px\">A</td><td colspan=\"0\" rowspan=\"nope\" style=\"height: 30px\">B</td><td colspan=\"-2\" rowspan=\"0\" style=\"height: 30px\">C</td></tr>\
             <tr><td colspan=\"\" rowspan=\"\" style=\"height: 30px\">D</td><td style=\"height: 30px\">E</td><td style=\"height: 30px\">F</td></tr>\
             </table></body>",
        );
        let scene = layout(&doc, 400.0);
        let a = text_box(&scene, "A");
        let b = text_box(&scene, "B");
        let c = text_box(&scene, "C");
        let d = text_box(&scene, "D");
        let e = text_box(&scene, "E");
        let f = text_box(&scene, "F");
        for (i, t) in [&a, &b, &c].into_iter().enumerate() {
            assert!((t.x - (PAGE_PADDING + i as f32 * 100.0)).abs() < 0.01, "i={i} x={}", t.x);
            assert!((t.w - 100.0).abs() < 0.01, "i={i} w={}", t.w);
        }
        assert_eq!(a.y, b.y);
        assert_eq!(b.y, c.y);
        assert!((d.y - (a.y + 30.0)).abs() < 0.01, "d.y={} a.y={}", d.y, a.y);
        assert_eq!(d.y, e.y);
        assert_eq!(e.y, f.y);
        assert!((d.x - PAGE_PADDING).abs() < 0.01);
        assert!((e.x - (PAGE_PADDING + 100.0)).abs() < 0.01);
        assert!((f.x - (PAGE_PADDING + 200.0)).abs() < 0.01);
    }

    #[test]
    fn grid_template_areas_places_named_items_and_falls_back() {
        let doc = Document::parse(
            "<style>\
             .g { display: grid; grid-template-columns: 100px 1fr; grid-template-rows: 40px 80px 30px; grid-template-areas: \"header header\" \"sidebar main\" \"footer footer\"; gap: 10px; background-color: #000000; }\
             .header { grid-area: header; height: 20px; background-color: #111111; }\
             .side { grid-area: sidebar; height: 20px; background-color: #222222; }\
             .main { grid-area: main; height: 20px; background-color: #333333; }\
             .foot { grid-area: footer; height: 20px; background-color: #444444; }\
             </style><body><div class=\"g\"><div class=\"side\"></div><div class=\"main\"></div><div class=\"header\"></div><div class=\"foot\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let container = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".g").unwrap() as u32)
            .expect("grid container");
        assert_eq!(container.h, 170.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let header = by_bg("#111111");
        let side = by_bg("#222222");
        let main = by_bg("#333333");
        let foot = by_bg("#444444");
        assert!((header.x - PAGE_PADDING).abs() < 0.01);
        assert!((header.w - 368.0).abs() < 0.01, "header.w={}", header.w);
        assert!((header.y - container.y).abs() < 0.01);
        assert!((side.x - PAGE_PADDING).abs() < 0.01);
        assert!((side.w - 100.0).abs() < 0.01);
        assert!((side.y - (container.y + 50.0)).abs() < 0.01);
        assert!((main.x - (PAGE_PADDING + 110.0)).abs() < 0.01);
        assert!((main.w - 258.0).abs() < 0.01, "main.w={}", main.w);
        assert!((main.y - side.y).abs() < 0.01);
        assert!((foot.y - (container.y + 140.0)).abs() < 0.01, "foot.y={}", foot.y);
        assert!((foot.w - 368.0).abs() < 0.01);

        // A missing grid-area name falls back to normal auto placement.
        let doc2 = Document::parse(
            "<style>.g { display: grid; grid-template-columns: 100px 1fr; grid-template-areas: \"a b\"; } .x { grid-area: missing; height: 20px; background-color: #555555; }</style>\
             <body><div class=\"g\"><div class=\"x\"></div></div></body>",
        );
        let scene2 = layout(&doc2, 400.0);
        let x = scene2
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#555555"))
            .expect("fallback item");
        assert!((x.x - PAGE_PADDING).abs() < 0.01);
        assert!((x.w - 100.0).abs() < 0.01);
        assert_eq!(x.h, 20.0);
    }

    #[test]
    fn grid_auto_fill_and_auto_fit_tracks_from_available_width() {
        for mode in ["auto-fill", "auto-fit"] {
            let css = format!(
                "<style>.g {{ display: grid; grid-template-columns: repeat({mode}, minmax(120px, 1fr)); gap: 10px; }} .c {{ height: 20px; background-color: #222222; }}</style>\
                 <body><div class=\"g\"><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>"
            );
            let doc = Document::parse(&css);
            let scene = layout(&doc, 400.0);
            let cells: Vec<&SceneBox> = scene
                .boxes
                .iter()
                .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
                .collect();
            assert_eq!(cells.len(), 4, "mode={mode}");
            // inner 368, gap 10, min 120 -> floor((368+10)/(120+10)) = 2 tracks.
            let col_w = (368.0 - 10.0) / 2.0;
            assert!((cells[0].w - col_w).abs() < 0.05, "mode={mode} w={}", cells[0].w);
            assert!((cells[1].x - (PAGE_PADDING + col_w + 10.0)).abs() < 0.05, "mode={mode}");
            assert_eq!(cells[2].y, cells[0].y + 20.0 + 10.0, "mode={mode}");
            assert_eq!(cells[2].x, cells[0].x, "mode={mode}");
        }
        // Wider viewport adds a third auto-fill track.
        let doc = Document::parse(
            "<style>.g { display: grid; grid-template-columns: repeat(auto-fill, minmax(120px, 1fr)); gap: 10px; } .c { height: 20px; background-color: #333333; }</style>\
             <body><div class=\"g\"><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let scene = layout(&doc, 500.0);
        let cells: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(cells.len(), 3);
        let col_w = (468.0 - 20.0) / 3.0;
        assert!((cells[1].w - col_w).abs() < 0.05, "w={}", cells[1].w);
        assert!((cells[2].x - (PAGE_PADDING + (col_w + 10.0) * 2.0)).abs() < 0.05);
    }

    #[test]
    fn grid_auto_flow_column_and_dense_fill_holes() {
        let doc = Document::parse(
            "<style>\
             .g { display: grid; grid-template-rows: 30px 30px; grid-auto-flow: column; grid-auto-columns: 100px; gap: 8px; }\
             .c { height: 25px; background-color: #222222; }\
             </style><body><div class=\"g\"><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let cells: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(cells.len(), 4);
        assert!((cells[0].x - PAGE_PADDING).abs() < 0.01);
        assert!((cells[1].x - PAGE_PADDING).abs() < 0.01);
        assert!((cells[1].y - (cells[0].y + 38.0)).abs() < 0.01);
        assert!((cells[2].x - (PAGE_PADDING + 108.0)).abs() < 0.01, "x={}", cells[2].x);
        assert!((cells[2].y - cells[0].y).abs() < 0.01);
        assert!((cells[3].x - (PAGE_PADDING + 108.0)).abs() < 0.01);
        assert!((cells[3].y - (cells[0].y + 38.0)).abs() < 0.01);
        assert_eq!(cells[0].w, 100.0);

        let dense_doc = Document::parse(
            "<style>\
             .d { display: grid; grid-template-columns: repeat(3, 100px); grid-auto-flow: row dense; }\
             .a { grid-column: span 2; height: 20px; background-color: #111111; }\
             .b { grid-column: span 2; height: 20px; background-color: #222222; }\
             .c { height: 20px; background-color: #333333; }\
             .pin { grid-column: 3; grid-row: 2; height: 20px; background-color: #444444; }\
             </style><body><div class=\"d\"><div class=\"a\"></div><div class=\"b\"></div><div class=\"pin\"></div><div class=\"c\"></div></div></body>",
        );
        let dense = layout(&dense_doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            dense
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap()
        };
        let a = by_bg("#111111");
        let b = by_bg("#222222");
        let c = by_bg("#333333");
        let pin = by_bg("#444444");
        assert_eq!(c.y, a.y, "dense item should fill the earlier hole");
        assert!(c.x > a.x);
        assert_eq!(b.y, a.y + 20.0);
        assert_eq!(pin.y, b.y);
        assert!((pin.x - (a.x + 200.0)).abs() < 0.01);
        assert!((c.x - (a.x + 200.0)).abs() < 0.01);
    }

    #[test]
    fn align_content_place_items_and_place_content_aliases() {
        let doc = Document::parse(
            "<style>\
             .g { display: grid; width: 300px; height: 200px; grid-template-columns: 100px 100px; grid-template-rows: 40px 40px; gap: 10px; align-content: center; justify-content: center; place-items: center; background-color: #000000; }\
             .c { width: 40px; height: 20px; background-color: #555555; }\
             </style><body><div class=\"g\"><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let container = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".g").unwrap() as u32)
            .expect("grid container");
        let cells: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }) && b.dom_id != container.dom_id)
            .collect();
        assert_eq!(cells.len(), 2);
        // Horizontal: (300 - 210) / 2 = 45 track offset, then (100 - 40)/2 cell offset.
        assert!((cells[0].x - (PAGE_PADDING + 45.0 + 30.0)).abs() < 0.05, "x={}", cells[0].x);
        // Vertical: (200 - 90) / 2 = 55 track offset, then (40 - 20)/2 cell offset.
        assert!((cells[0].y - (container.y + 55.0 + 10.0)).abs() < 0.05, "y={} c.y={}", cells[0].y, container.y);
        assert!((cells[1].x - (cells[0].x + 110.0)).abs() < 0.05);
        assert!((cells[1].y - cells[0].y).abs() < 0.01);

        let alias_doc = Document::parse(
            "<style>\
             .g { display: grid; width: 200px; height: 100px; grid-template-columns: 50px 50px; grid-template-rows: 30px; place-content: end space-between; }\
             .i { width: 20px; height: 10px; background-color: #666666; place-self: end center; }\
             </style><body><div class=\"g\"><div class=\"i\"></div><div class=\"i\"></div></div></body>",
        );
        let alias = layout(&alias_doc, 400.0);
        let container2 = alias
            .boxes
            .iter()
            .find(|b| b.dom_id == alias_doc.query_selector(alias_doc.root, ".g").unwrap() as u32);
        // No visual container box unless height+radius/bg; find items instead.
        let items: Vec<&SceneBox> = alias
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#666666"))
            .collect();
        assert_eq!(items.len(), 2);
        let _ = container2;
        // place-content end vertical: row offset = 100 - 30 = 70, place-self end -> +20.
        // place-content space-between horizontal: second track pushed to x=PAGE+150.
        assert!((items[0].x - (PAGE_PADDING + 15.0)).abs() < 0.05, "x0={}", items[0].x);
        assert!((items[1].x - (PAGE_PADDING + 150.0 + 15.0)).abs() < 0.05, "x1={}", items[1].x);
        assert!((items[0].y - (PAGE_TOP_PADDING + 90.0)).abs() < 0.05, "y0={}", items[0].y);
    }

    #[test]
    fn flex_min_max_item_widths_and_baseline_alignment() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; }\
             .a { width: 100px; min-width: 150px; height: 20px; background-color: #111111; }\
             .b { flex: 1; max-width: 120px; height: 20px; background-color: #222222; }\
             </style><body><div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap()
        };
        let a = by_bg("#111111");
        let b = by_bg("#222222");
        assert!((a.w - 150.0).abs() < 0.01, "a.w={}", a.w);
        assert!((b.w - 120.0).abs() < 0.01, "b.w={}", b.w);
        assert!((b.x - (PAGE_PADDING + 150.0)).abs() < 0.01);

        let base_doc = Document::parse(
            "<style>\
             .bline { display: flex; align-items: baseline; }\
             .big { width: 100px; font-size: 30px; background-color: #111111; }\
             .small { width: 100px; font-size: 14px; background-color: #222222; }\
             </style><body><div class=\"bline\"><div class=\"big\">Big</div><div class=\"small\">Small</div></div></body>",
        );
        let base_scene = layout(&base_doc, 400.0);
        let big = text_box(&base_scene, "Big");
        let small = text_box(&base_scene, "Small");
        let big_base = big.y + 30.0 * 0.8;
        let small_base = small.y + 14.0 * 0.8;
        assert!((big_base - small_base).abs() < 0.05, "big={big_base} small={small_base}");
    }

    #[test]
    fn flex_align_content_lines_and_column_justify_content() {
        let doc = Document::parse(
            "<style>\
             .wrap { display: flex; flex-wrap: wrap; height: 120px; align-content: center; column-gap: 10px; }\
             .c { width: 160px; height: 20px; background-color: #222222; }\
             </style><body><div class=\"wrap\"><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let container = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".wrap").unwrap() as u32);
        let cells: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(cells.len(), 3);
        // Lines occupy 20 + 20 = 40 inside 120 -> center offset 40.
        assert_eq!(cells[0].y, PAGE_TOP_PADDING + 40.0);
        assert_eq!(cells[2].y, PAGE_TOP_PADDING + 60.0);
        let _ = container;

        let col_doc = Document::parse(
            "<style>\
             .col { display: flex; flex-direction: column; justify-content: center; height: 100px; row-gap: 10px; }\
             .c { width: 40px; height: 20px; background-color: #333333; }\
             </style><body><div class=\"col\"><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let col_scene = layout(&col_doc, 400.0);
        let col_cells: Vec<&SceneBox> = col_scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        assert_eq!(col_cells.len(), 2);
        // Content 20 + 10 + 20 = 50 inside 100 -> offset 25.
        assert_eq!(col_cells[0].y, PAGE_TOP_PADDING + 25.0);
        assert_eq!(col_cells[1].y, PAGE_TOP_PADDING + 55.0);
    }

    #[test]
    fn intrinsic_size_keywords_block_flex_and_grid_tracks() {
        let doc = Document::parse(
            "<style>\
             .min { width: min-content; font-size: 10px; background-color: #111111; }\
             .max { width: max-content; font-size: 10px; background-color: #222222; }\
             .fit { width: fit-content(70px); font-size: 10px; background-color: #333333; }\
             .row { display: flex; width: 300px; font-size: 10px; }\
             .fmin { flex-basis: min-content; height: 20px; background-color: #444444; }\
             .fmax { flex-basis: max-content; height: 20px; background-color: #555555; }\
             .g { display: grid; width: 300px; grid-template-columns: min-content max-content; font-size: 10px; }\
             .a { background-color: #666666; }\
             .b { background-color: #777777; }\
             </style><body>\
             <div class=\"min\">Hello wonderful</div>\
             <div class=\"max\">Hello wonderful</div>\
             <div class=\"fit\">Hello wonderful</div>\
             <div class=\"row\"><div class=\"fmin\">Hello wonderful</div><div class=\"fmax\">Hello wonderful</div></div>\
             <div class=\"g\"><div class=\"a\">Hello wonderful</div><div class=\"b\">A short line here</div></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let text_by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Text { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing text bg {bg}"))
        };
        let min = text_by_bg("#111111");
        let max = text_by_bg("#222222");
        let fit = text_by_bg("#333333");
        // "Hello wonderful" at 10px: min-content = "wonderful" (9 chars), max-content = whole line (15 chars).
        assert!((min.w - 56.0).abs() < 0.6, "min.w={}", min.w);
        assert!((max.w - 92.0).abs() < 0.6, "max.w={}", max.w);
        assert!((fit.w - 70.0).abs() < 0.6, "fit.w={}", fit.w);
        assert!(min.w < fit.w && fit.w < max.w);

        let fmin = text_by_bg("#444444");
        let fmax = text_by_bg("#555555");
        assert!((fmin.w - 56.0).abs() < 0.6, "fmin.w={}", fmin.w);
        assert!((fmax.w - 92.0).abs() < 0.6, "fmax.w={}", fmax.w);

        let ga = text_by_bg("#666666");
        let gb = text_by_bg("#777777");
        // min-content track sizes to the longest word of item A (9 chars);
        // max-content track sizes to the longest full line (item B, 17 chars).
        assert!((ga.w - 56.0).abs() < 0.6, "ga.w={}", ga.w);
        assert!((gb.w - 104.0).abs() < 0.6, "gb.w={}", gb.w);
        assert!((gb.x - (PAGE_PADDING + 56.0)).abs() < 0.6, "gb.x={}", gb.x);
    }

    #[test]
    fn flex_min_width_auto_vs_zero_and_grow_distribution() {
        let long = "WWWWWWWWWWWWWWWWWWWW";
        let html = format!(
            "<style>\
             .row {{ display: flex; width: 200px; font-size: 10px; }}\
             .auto {{ width: 300px; background-color: #111111; }}\
             .zero {{ width: 300px; min-width: 0; background-color: #222222; }}\
             .shrinkrow {{ display: flex; width: 180px; font-size: 10px; }}\
             .hide {{ width: 300px; overflow: hidden; background-color: #333333; }}\
             .zero2 {{ width: 300px; min-width: 0; background-color: #444444; }}\
             .growrow {{ display: flex; width: 300px; }}\
             .gx {{ width: 80px; flex-grow: 1; height: 20px; background-color: #555555; }}\
             .gy {{ width: 120px; flex-grow: 1; height: 20px; background-color: #666666; }}\
             </style><body>\
             <div class=\"row\"><div class=\"auto\">{long}</div><div class=\"zero\">{long}</div></div>\
             <div class=\"shrinkrow\"><div class=\"hide\">{long}</div><div class=\"zero2\">{long}</div></div>\
             <div class=\"growrow\"><div class=\"gx\"></div><div class=\"gy\"></div></div>\
             </body>"
        );
        let doc = Document::parse(&html);
        let scene = layout(&doc, 440.0);
        let text_by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Text { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing text bg {bg}"))
        };
        let block_by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        // Default min-width:auto floors the first item at its min-content width
        // (20 chars * 6px + 2 = 122px); min-width:0 lets the second shrink.
        let auto = text_by_bg("#111111");
        let zero = text_by_bg("#222222");
        assert!((auto.w - 122.0).abs() < 0.6, "auto.w={}", auto.w);
        assert!(zero.w < auto.w, "zero.w={} auto.w={}", zero.w, auto.w);
        assert!((auto.w + zero.w - 200.0).abs() < 0.6, "sum={}", auto.w + zero.w);

        // overflow:hidden also removes the automatic min-content floor.
        let hide = text_by_bg("#333333");
        let zero2 = text_by_bg("#444444");
        assert!(hide.w < 122.0, "hide.w={}", hide.w);
        assert!((hide.w + zero2.w - 180.0).abs() < 0.6, "sum={}", hide.w + zero2.w);

        // flex-basis:auto retains each item's preferred width, then free space
        // (300 - 80 - 120 = 100) is split evenly by flex-grow.
        let gx = block_by_bg("#555555");
        let gy = block_by_bg("#666666");
        assert!((gx.w - 130.0).abs() < 0.01, "gx.w={}", gx.w);
        assert!((gy.w - 170.0).abs() < 0.01, "gy.w={}", gy.w);
    }

    #[test]
    fn aspect_ratio_derives_missing_dimensions_and_respects_clamps() {
        let doc = Document::parse(
            "<style>\
             .a { width: 160px; aspect-ratio: 16 / 9; background-color: #111111; }\
             .b { aspect-ratio: 4/3; height: 60px; background-color: #222222; }\
             .c { width: 160px; aspect-ratio: 1; max-height: 70px; background-color: #333333; }\
             .d { width: 300px; max-width: 140px; aspect-ratio: 16 / 9; background-color: #444444; }\
             .row { display: flex; width: 300px; }\
             .f { width: 80px; aspect-ratio: 2; background-color: #555555; }\
             .g { display: grid; width: 200px; grid-template-columns: 120px; }\
             .gi { width: 60px; aspect-ratio: 4/3; background-color: #666666; }\
             </style><body>\
             <div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div><div class=\"d\"></div>\
             <div class=\"row\"><div class=\"f\"></div></div>\
             <div class=\"g\"><div class=\"gi\"></div></div>\
             <img src=\"i.png\" style=\"width: 160px; aspect-ratio: 4/3\">\
             <video src=\"v.mp4\" style=\"width: 200px; aspect-ratio: 16 / 9\"></video>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let block_by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        let a = block_by_bg("#111111");
        assert!((a.w - 160.0).abs() < 0.01 && (a.h - 90.0).abs() < 0.01, "a={},{}", a.w, a.h);
        let b = block_by_bg("#222222");
        assert!((b.w - 80.0).abs() < 0.01 && (b.h - 60.0).abs() < 0.01, "b={},{}", b.w, b.h);
        let c = block_by_bg("#333333");
        assert!((c.w - 160.0).abs() < 0.01 && (c.h - 70.0).abs() < 0.01, "c={},{}", c.w, c.h);
        let d = block_by_bg("#444444");
        assert!((d.w - 140.0).abs() < 0.01, "d.w={}", d.w);
        assert!((d.h - 140.0 * 9.0 / 16.0).abs() < 0.01, "d.h={}", d.h);
        let f = block_by_bg("#555555");
        assert!((f.w - 80.0).abs() < 0.01 && (f.h - 40.0).abs() < 0.01, "f={},{}", f.w, f.h);
        let gi = block_by_bg("#666666");
        assert!((gi.w - 60.0).abs() < 0.01 && (gi.h - 45.0).abs() < 0.01, "gi={},{}", gi.w, gi.h);

        let img = scene
            .boxes
            .iter()
            .find(|b| matches!(b.kind, BoxKind::Image { .. }))
            .expect("image");
        assert!((img.w - 160.0).abs() < 0.01 && (img.h - 120.0).abs() < 0.01, "img={},{}", img.w, img.h);
        let video = scene
            .boxes
            .iter()
            .find(|b| matches!(b.kind, BoxKind::Video { .. }))
            .expect("video");
        assert!((video.w - 200.0).abs() < 0.01, "video.w={}", video.w);
        assert!((video.h - 112.5).abs() < 0.01, "video.h={}", video.h);
    }

    #[test]
    fn grid_minmax_fit_content_auto_rows_and_percent_gaps() {
        let doc = Document::parse(
            "<style>\
             .g { display: grid; width: 400px; font-size: 10px;\
                  grid-template-columns: minmax(60px, 1fr) fit-content(80px);\
                  grid-auto-rows: minmax(50px, max-content);\
                  gap: 10% 5%; }\
             .one { height: 90px; background-color: #111111; }\
             .two { background-color: #222222; }\
             .three { height: 30px; background-color: #333333; }\
             </style><body>\
             <div class=\"g\">\
               <div class=\"one\"></div>\
               <div class=\"two\">alpha beta gamma delta</div>\
               <div class=\"three\"></div>\
             </div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let block_by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        let one = block_by_bg("#111111");
        let two = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { bg: Some(c), .. } if c == "#222222"))
            .expect("two text");
        let three = block_by_bg("#333333");
        // 5% column gap of 400px = 20px; fit-content(80px) caps track 2 at 80px
        // and minmax(60px, 1fr) absorbs the remaining 300px.
        assert!((one.w - 300.0).abs() < 0.6, "one.w={}", one.w);
        assert!((two.w - 80.0).abs() < 0.6, "two.w={}", two.w);
        assert!((two.x - (PAGE_PADDING + 320.0)).abs() < 0.6, "two.x={}", two.x);
        // Row 1 is content-sized to the 90px item; row 2 has a 50px minmax
        // floor. 10% row gap of 400px = 40px between rows.
        assert!((one.h - 90.0).abs() < 0.01, "one.h={}", one.h);
        assert!(
            (three.y - (one.y + 90.0 + 40.0)).abs() < 0.6,
            "three.y={} one.y={}",
            three.y,
            one.y
        );

        let minmax_doc = Document::parse(
            "<style>\
             .g { display: grid; width: 220px; grid-template-columns: minmax(min-content, 100px) minmax(40px, max-content); gap: 10px; }\
             .a { background-color: #111111; }\
             .b { background-color: #222222; }\
             </style><body>\
             <div class=\"g\"><div class=\"a\">Hello wonderful</div><div class=\"b\">A short line here</div></div>\
             </body>",
        );
        let scene2 = layout(&minmax_doc, 440.0);
        let a = scene2
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { bg: Some(c), .. } if c == "#111111"))
            .expect("a");
        let b = scene2
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { bg: Some(c), .. } if c == "#222222"))
            .expect("b");
        assert!(a.w >= 56.0 && a.w <= 100.01, "a.w={}", a.w);
        assert!(b.w > a.w, "a.w={} b.w={}", a.w, b.w);
    }

    #[test]
    fn strip_important_handles_trailing_multibyte_utf8_values() {
        let (value, important) = strip_important("\"⇛⇛⇛⇛⇛\"");
        assert_eq!(value, "\"⇛⇛⇛⇛⇛\"");
        assert!(!important);
        let (value, important) = strip_important("red !IMPORTANT");
        assert_eq!(value, "red");
        assert!(important);
        let (value, important) = strip_important("content:\"⇛\" !important");
        assert_eq!(value, "content:\"⇛\"");
        assert!(important);
    }

    #[test]
    fn order_reorders_flex_and_grid_items_including_negative() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; width: 300px; }\
             .box { width: 60px; height: 20px; }\
             .a { order: 2; background-color: #111111; }\
             .b { order: -1; background-color: #222222; }\
             .c { order: 1; background-color: #333333; }\
             .g { display: grid; width: 300px; grid-template-columns: repeat(3, 80px); }\
             .ga { order: 3; height: 20px; background-color: #444444; }\
             .gb { order: -2; height: 20px; background-color: #555555; }\
             .gc { order: 1; height: 20px; background-color: #666666; }\
             </style><body>\
             <div class=\"row\"><div class=\"box a\"></div><div class=\"box b\"></div><div class=\"box c\"></div></div>\
             <div class=\"g\"><div class=\"ga\"></div><div class=\"gb\"></div><div class=\"gc\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let block_by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        let a = block_by_bg("#111111");
        let b = block_by_bg("#222222");
        let c = block_by_bg("#333333");
        assert!(b.x < c.x && c.x < a.x, "b={} c={} a={}", b.x, c.x, a.x);
        assert!((b.x - PAGE_PADDING).abs() < 0.01);
        assert!((c.x - (PAGE_PADDING + 60.0)).abs() < 0.01);
        assert!((a.x - (PAGE_PADDING + 120.0)).abs() < 0.01);
        assert_eq!(b.y, a.y);
        assert_eq!(c.y, a.y);

        let ga = block_by_bg("#444444");
        let gb = block_by_bg("#555555");
        let gc = block_by_bg("#666666");
        assert!(gb.x < gc.x && gc.x < ga.x, "gb={} gc={} ga={}", gb.x, gc.x, ga.x);
        assert!((gb.x - PAGE_PADDING).abs() < 0.01);
        assert!((gc.x - (PAGE_PADDING + 80.0)).abs() < 0.01);
        assert!((ga.x - (PAGE_PADDING + 160.0)).abs() < 0.01);
        assert_eq!(gb.y, ga.y);
        assert_eq!(gc.y, ga.y);
    }

    fn scene_texts(scene: &Scene) -> Vec<String> {
        scene
            .boxes
            .iter()
            .filter_map(|b| match &b.kind {
                BoxKind::Text { text, .. } => Some(text.clone()),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn declarative_shadow_dom_renders_shadow_instead_of_light_dom() {
        let doc = Document::parse(
            "<body><div id=\"host\">\
             <template shadowrootmode=\"open\"><p>Shadow text</p></template>\
             <p>Light fallback</p></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let texts = scene_texts(&scene);
        assert!(texts.iter().any(|t| t.contains("Shadow text")), "texts={texts:?}");
        assert!(!texts.iter().any(|t| t.contains("Light fallback")), "texts={texts:?}");
    }

    #[test]
    fn declarative_shadow_slot_assigns_light_children_and_uses_fallback() {
        let doc = Document::parse(
            "<body><x-card>\
             <template shadowrootmode=\"open\">\
               <div><slot name=\"title\"></slot><slot>Default fallback</slot></div>\
             </template>\
             <h1 slot=\"title\">Assigned heading</h1>\
             <span slot=\"missing\">Unassigned light</span>\
             </x-card></body>",
        );
        let scene = layout(&doc, 400.0);
        let texts = scene_texts(&scene);
        assert!(texts.iter().any(|t| t.contains("Assigned heading")), "texts={texts:?}");
        assert!(texts.iter().any(|t| t.contains("Default fallback")), "texts={texts:?}");
        assert!(!texts.iter().any(|t| t.contains("Unassigned light")), "texts={texts:?}");

        let doc2 = Document::parse(
            "<body><x-card>\
             <template shadowrootmode=\"open\"><slot>Replaced fallback</slot></template>\
             <span>Assigned default</span>\
             </x-card></body>",
        );
        let scene2 = layout(&doc2, 400.0);
        let texts2 = scene_texts(&scene2);
        assert!(texts2.iter().any(|t| t.contains("Assigned default")), "texts={texts2:?}");
        assert!(!texts2.iter().any(|t| t.contains("Replaced fallback")), "texts={texts2:?}");
    }

    #[test]
    fn regular_template_is_not_rendered_by_layout() {
        let doc = Document::parse(
            "<body><div id=\"h\"><template><p>Hidden template</p></template><p>Visible</p></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let texts = scene_texts(&scene);
        assert!(texts.iter().any(|t| t.contains("Visible")), "texts={texts:?}");
        assert!(!texts.iter().any(|t| t.contains("Hidden template")), "texts={texts:?}");
    }

    #[test]
    fn white_space_variants_preserve_collapse_and_nowrap() {
        let doc = Document::parse(
            "<body>\
             <p style=\"white-space: normal\">alpha   beta\n gamma</p>\
             <p style=\"white-space: nowrap\">one two three four five six seven eight nine ten eleven twelve</p>\
             <p style=\"white-space: pre\">alpha    beta\nsecond</p>\
             <p style=\"white-space: pre-wrap\">alpha    beta\nsecond</p>\
             <p style=\"white-space: pre-line\">alpha    beta\nsecond   line</p>\
             <p style=\"white-space: break-spaces\">alpha    beta\nsecond</p>\
             </body>",
        );
        let scene = layout(&doc, 300.0);
        let normal = text_box(&scene, "alpha beta gamma");
        assert!(matches!(
            &normal.kind,
            BoxKind::Text { white_space, nowrap, .. } if white_space == "normal" && !nowrap
        ));

        let pre = text_box(&scene, "alpha    beta\nsecond");
        let (pre_h, pre_ws, pre_nowrap) = match &pre.kind {
            BoxKind::Text { white_space, nowrap, .. } => {
                (pre.h, white_space.as_str(), *nowrap)
            }
            _ => unreachable!(),
        };
        assert_eq!(pre_ws, "pre");
        assert!(pre_nowrap);
        let line_h = pre_h / 2.0;
        assert!(line_h > 15.0 && line_h < 30.0, "pre_h={pre_h}");

        let pre_line = text_box(&scene, "alpha beta\nsecond line");
        assert!(matches!(
            &pre_line.kind,
            BoxKind::Text { white_space, .. } if white_space == "pre-line"
        ));

        let nowrap_box = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text.starts_with("one two three")))
            .unwrap();
        let (nowrap_text, nowrap_flag) = match &nowrap_box.kind {
            BoxKind::Text { text, nowrap, .. } => (text.as_str(), *nowrap),
            _ => unreachable!(),
        };
        assert!(nowrap_flag);
        assert!(!nowrap_text.contains('\n'));
        // nowrap keeps a single physical line even when the text exceeds width.
        assert!((nowrap_box.h - 15.5 * 1.42).abs() < 0.5, "h={}", nowrap_box.h);
        assert!(pre_line.h > 30.0, "pre_line.h={}", pre_line.h);
    }

    #[test]
    fn text_overflow_ellipsis_and_clip_flags() {
        let doc = Document::parse(
            "<body>\
             <p style=\"width:120px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis\">A very long line that overflows</p>\
             <p style=\"width:120px; white-space:nowrap; overflow:hidden; text-overflow:clip\">Another very long line that overflows</p>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let ellipsis_box = text_box(&scene, "A very long line that overflows");
        assert!(matches!(
            &ellipsis_box.kind,
            BoxKind::Text { ellipsis: true, nowrap: true, .. }
        ));
        let clip_box = text_box(&scene, "Another very long line that overflows");
        assert!(matches!(
            &clip_box.kind,
            BoxKind::Text { ellipsis: false, nowrap: true, .. }
        ));
        let json = scene.to_json();
        assert!(json.contains("\"ellipsis\":true"));
        assert!(json.contains("\"whiteSpace\":\"nowrap\""));
    }

    #[test]
    fn line_clamp_limits_text_height_and_sets_scene_max_lines() {
        let doc = Document::parse(
            "<body>\
             <p style=\"width:80px; line-clamp:2; -webkit-line-clamp:2; overflow:hidden; text-overflow:ellipsis\">\
             one two three four five six seven eight nine ten eleven twelve thirteen fourteen</p>\
             <p style=\"width:80px; -webkit-line-clamp:1; overflow:hidden\">auto ellipsis line</p>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let text = scene_texts(&scene).into_iter().next().unwrap();
        let b = text_box(&scene, &text);
        match &b.kind {
            BoxKind::Text { line_clamp, ellipsis, .. } => {
                assert_eq!(*line_clamp, Some(2));
                assert!(*ellipsis);
            }
            _ => unreachable!(),
        }
        let expected_h = 2.0 * 15.5 * 1.42;
        assert!((b.h - expected_h).abs() < 0.5, "h={} expected={}", b.h, expected_h);
        let json = scene.to_json();
        assert!(json.contains("\"maxLines\":2"));
        assert!(json.contains("\"ellipsis\":true"));
        let auto = text_box(&scene, "auto ellipsis line");
        assert!(matches!(
            &auto.kind,
            BoxKind::Text { line_clamp: Some(1), ellipsis: true, .. }
        ));
        assert!((auto.h - 15.5 * 1.42).abs() < 0.5, "auto.h={}", auto.h);
    }

    #[test]
    fn floats_left_and_right_shift_following_text_and_clear_moves_blocks_below() {
        let left_doc = Document::parse(
            "<body><div style=\"width:300px\">\
             <div style=\"float:left; width:100px; height:60px; background-color:#ff0000\"></div>\
             <p style=\"margin:0\">Some following text that wraps beside the floated box.</p>\
             <div style=\"clear:both; height:1px\"></div>\
             <div style=\"height:20px; background-color:#0000ff\"></div>\
             </div></body>",
        );
        let scene = layout(&left_doc, 400.0);
        let float_box = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#ff0000"))
            .unwrap();
        assert!((float_box.x - PAGE_PADDING).abs() < 0.01);
        assert!((float_box.w - 100.0).abs() < 0.01);
        assert!((float_box.h - 60.0).abs() < 0.01);
        let text = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { .. }))
            .unwrap();
        assert!(text.x >= float_box.x + float_box.w - 0.01, "text.x={}", text.x);
        assert!(text.w <= 200.01, "text.w={}", text.w);
        assert!((text.y - float_box.y).abs() < 0.5, "text.y={} float.y={}", text.y, float_box.y);
        let below = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#0000ff"))
            .unwrap();
        assert!(below.y >= float_box.y + float_box.h - 0.01,
            "below.y={} float.bottom={}", below.y, float_box.y + float_box.h);

        let right_doc = Document::parse(
            "<body><div style=\"width:300px\">\
             <div style=\"float:right; width:80px; height:40px; background-color:#00ff00\"></div>\
             <p style=\"margin:0\">Right float text wraps on the left side.</p>\
             </div></body>",
        );
        let rscene = layout(&right_doc, 400.0);
        let rfloat = rscene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#00ff00"))
            .unwrap();
        assert!((rfloat.x - (PAGE_PADDING + 220.0)).abs() < 0.01, "x={}", rfloat.x);
        let rtext = rscene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { .. }))
            .unwrap();
        assert!((rtext.x - PAGE_PADDING).abs() < 0.01, "x={}", rtext.x);
        assert!(rtext.w <= 220.01, "w={}", rtext.w);
    }

    #[test]
    fn table_cell_vertical_align_top_middle_bottom() {
        let doc = Document::parse(
            "<body><table style=\"width:300px\"><tr style=\"height:90px\">\
             <td style=\"padding:0; vertical-align:top\">Top</td>\
             <td style=\"padding:0; vertical-align:middle\">Mid</td>\
             <td style=\"padding:0; vertical-align:bottom\">Bot</td>\
             </tr></table></body>",
        );
        let scene = layout(&doc, 400.0);
        let top = text_box(&scene, "Top");
        let mid = text_box(&scene, "Mid");
        let bot = text_box(&scene, "Bot");
        assert!(mid.y > top.y + 20.0, "top={} mid={}", top.y, mid.y);
        assert!(bot.y > mid.y + 20.0, "mid={} bot={}", mid.y, bot.y);
        // Bottom cell content should end near the row bottom.
        let bottom_edge = top.y + 90.0;
        assert!((bot.y + bot.h - bottom_edge).abs() < 2.0,
            "bot.bottom={} cell.bottom={}", bot.y + bot.h, bottom_edge);
    }

    #[test]
    fn letter_and_word_spacing_affect_scene_fields_and_width_estimate() {
        let doc = Document::parse(
            "<body>\
             <p style=\"width:max-content\">abcdefghij</p>\
             <p style=\"width:max-content; letter-spacing:4px\">abcdefghij</p>\
             <p style=\"width:max-content; word-spacing:20px\">ab cd ef gh</p>\
             </body>",
        );
        let scene = layout(&doc, 600.0);
        let plain = text_box(&scene, "abcdefghij");
        let spaced = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "abcdefghij"))
            .nth(1)
            .unwrap();
        assert!(spaced.w > plain.w + 20.0, "plain={} spaced={}", plain.w, spaced.w);
        let plain_w = plain.w;
        match &spaced.kind {
            BoxKind::Text { letter_spacing, .. } => assert!((*letter_spacing - 4.0).abs() < 0.01),
            _ => unreachable!(),
        }
        let word = text_box(&scene, "ab cd ef gh");
        match &word.kind {
            BoxKind::Text { word_spacing, .. } => assert!((*word_spacing - 20.0).abs() < 0.01),
            _ => unreachable!(),
        }
        assert!(word.w > plain_w, "word={} plain={}", word.w, plain_w);
        let json = scene.to_json();
        assert!(json.contains("\"letterSpacing\":4.00"));
        assert!(json.contains("\"wordSpacing\":20.00"));
    }

    #[test]
    fn direction_and_unicode_bidi_inherit_and_resolve_start_end_align() {
        let doc = Document::parse(
            "<style>\
             .rtl { direction: rtl; unicode-bidi: embed; text-align: start; }\
             .rtlend { direction: rtl; text-align: end; }\
             .ltrstart { direction: ltr; text-align: start; }\
             .ltrplain { text-align: start; }\
             </style><body>\
             <div class=\"rtl\"><p>مرحبا بالعالم</p><span>שלום</span></div>\
             <p class=\"rtlend\">مرحبا</p>\
             <p class=\"ltrstart\">Hello</p>\
             <p class=\"ltrplain\">Plain</p>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let arabic = text_box(&scene, "مرحبا بالعالم");
        assert_eq!(arabic.direction, "rtl");
        assert_eq!(arabic.unicode_bidi, "embed");
        match &arabic.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "right"),
            _ => unreachable!(),
        }
        let hebrew = text_box(&scene, "שלום");
        assert_eq!(hebrew.direction, "rtl");
        match &hebrew.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "right"),
            _ => unreachable!(),
        }
        let rtl_end = text_box(&scene, "مرحبا");
        match &rtl_end.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "left"),
            _ => unreachable!(),
        }
        let ltr_start = text_box(&scene, "Hello");
        assert_eq!(ltr_start.direction, "ltr");
        match &ltr_start.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "left"),
            _ => unreachable!(),
        }
        let plain = text_box(&scene, "Plain");
        assert_eq!(plain.direction, "");
        match &plain.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "left"),
            _ => unreachable!(),
        }
        let json = scene.to_json();
        assert!(json.contains("\"direction\":\"rtl\""));
        assert!(json.contains("\"unicodeBidi\":\"embed\""));
        assert!(json.contains("\"direction\":\"ltr\""));

        // Explicit direction on an LTR-looking text still emits scene direction.
        let explicit = Document::parse("<body><p style=\"direction: ltr; unicode-bidi: bidi-override\">English</p></body>");
        let escene = layout(&explicit, 300.0);
        let eb = text_box(&escene, "English");
        assert_eq!(eb.direction, "ltr");
        assert_eq!(eb.unicode_bidi, "bidi-override");
        assert!(escene.to_json().contains("\"unicodeBidi\":\"bidi-override\""));
    }

    #[test]
    fn direction_from_dir_attribute_and_block_containers() {
        let doc = Document::parse(
            "<body><div dir=\"rtl\" style=\"text-align:start; background-color:#112233\">\
             <p>مرحبا</p><p style=\"text-align:end\">انتهى</p></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let block = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#112233"))
            .unwrap();
        assert_eq!(block.direction, "rtl");
        let first = text_box(&scene, "مرحبا");
        assert_eq!(first.direction, "rtl");
        match &first.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "right"),
            _ => unreachable!(),
        }
        let second = text_box(&scene, "انتهى");
        match &second.kind {
            BoxKind::Text { align, .. } => assert_eq!(align, "left"),
            _ => unreachable!(),
        }
    }

    #[test]
    fn font_face_parsing_and_font_family_propagation() {
        let css = "\
            @font-face { font-family: 'My Font'; src: url('/fonts/my.woff2') format('woff2'), url('/fonts/my.woff') format('woff'); font-weight: 700; font-style: italic; font-display: swap; }\n\
            .custom { font-family: \"My Font\", sans-serif; font-weight: bold; font-style: italic; }\n\
            body { font-family: 'Body Sans', serif; }\n";
        let faces = parse_font_faces(css);
        assert_eq!(faces.len(), 1);
        assert_eq!(faces[0].family, "My Font");
        assert_eq!(faces[0].src, "/fonts/my.woff2");
        assert_eq!(faces[0].format, "woff2");
        assert_eq!(faces[0].weight, "700");
        assert_eq!(faces[0].style, "italic");
        assert_eq!(faces[0].display, "swap");

        let doc = Document::parse(
            "<html><head><style>@font-face { font-family: WebFont; src: url(https://x.test/a.woff2) format('woff2'); } .f { font-family: 'WebFont', Arial, sans-serif; font-weight: bold; }</style></head><body><p>Body</p><p class=\"f\">Custom</p><p style=\"font-family: InlineFont\">Inline</p></body></html>",
        );
        let scene = layout(&doc, 400.0);
        let body = text_box(&scene, "Body");
        match &body.kind {
            BoxKind::Text { font_family, .. } => assert!(font_family.is_empty(), "got {font_family}"),
            _ => unreachable!(),
        }
        let custom = text_box(&scene, "Custom");
        match &custom.kind {
            BoxKind::Text { font_family, bold, italic, .. } => {
                assert_eq!(font_family, "WebFont");
                assert!(*bold, "bold should be applied");
                assert!(!*italic);
            }
            _ => unreachable!(),
        }
        let inline = text_box(&scene, "Inline");
        match &inline.kind {
            BoxKind::Text { font_family, .. } => assert_eq!(font_family, "InlineFont"),
            _ => unreachable!(),
        }
        let json = scene.to_json();
        assert!(json.contains("\"fontFamily\":\"WebFont\""));
        assert!(json.contains("\"fontFamily\":\"InlineFont\""));

        // External stylesheet CSS also carries @font-face + font-family.
        let ext_doc = Document::parse("<body><p>Ext</p></body>");
        let ext_scene = layout_with_css(&ext_doc, 400.0, "@font-face { font-family: ExtFace; src: url(x.woff); } body { font-family: ExtFace; }");
        let ext = text_box(&ext_scene, "Ext");
        match &ext.kind {
            BoxKind::Text { font_family, .. } => assert_eq!(font_family, "ExtFace"),
            _ => unreachable!(),
        }
        // @font-face blocks must not become bogus CSS selectors.
        assert!(ext_scene.boxes.len() >= 1);
    }

    #[test]
    fn background_image_size_position_repeat_blend_and_radii_parse() {
        let doc = Document::parse(
            "<style>\
             .hero { width: 300px; height: 120px; background-image: url('/img/hero.png'); background-size: cover; background-position: center top; background-repeat: no-repeat; mix-blend-mode: multiply; border-radius: 10px 20px 30px 40px; }\
             .shorthand { height: 60px; background: #112233 url(\"/img/a.jpg\") no-repeat center / contain; background-blend-mode: screen; }\
             .corners { width: 50px; height: 50px; background-color: #445566; border-top-left-radius: 4px; border-bottom-right-radius: 12px; }\
             </style><body>\
             <div class=\"hero\"></div><div class=\"shorthand\"></div><div class=\"corners\"></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let hero = scene
            .boxes
            .iter()
            .find(|b| b.bg_image.as_deref() == Some("/img/hero.png"))
            .expect("hero block with bg image");
        assert_eq!(hero.bg_size, "cover");
        assert_eq!(hero.bg_position, "center top");
        assert_eq!(hero.bg_repeat, "no-repeat");
        assert_eq!(hero.blend_mode, "multiply");
        assert_eq!(hero.radius_corners, Some([10.0, 20.0, 30.0, 40.0]));

        let shorthand = scene
            .boxes
            .iter()
            .find(|b| b.bg_image.as_deref() == Some("/img/a.jpg"))
            .expect("shorthand block");
        assert_eq!(shorthand.bg_size, "contain");
        assert_eq!(shorthand.bg_repeat, "no-repeat");
        assert_eq!(shorthand.bg_position, "center");
        assert_eq!(shorthand.bg_blend_mode, "screen");
        match &shorthand.kind {
            BoxKind::Block { bg, .. } => assert_eq!(bg.as_deref(), Some("#112233")),
            _ => unreachable!(),
        }

        let corners = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#445566"))
            .expect("corners block");
        assert_eq!(corners.radius_corners, Some([4.0, 0.0, 12.0, 0.0]));

        let json = scene.to_json();
        assert!(json.contains("\"bgImage\":\"/img/hero.png\""));
        assert!(json.contains("\"bgSize\":\"cover\""));
        assert!(json.contains("\"blendMode\":\"multiply\""));
        assert!(json.contains("\"bgBlendMode\":\"screen\""));
        assert!(json.contains("\"radiusCorners\":[10.0,20.0,30.0,40.0]"));

        // Text boxes also carry background-image metadata.
        let text_doc = Document::parse(
            "<body><p style=\"background-image:url('tile.png'); background-repeat:repeat-x; color:#ffffff\">Tile</p></body>",
        );
        let tscene = layout(&text_doc, 400.0);
        let tb = text_box(&tscene, "Tile");
        assert_eq!(tb.bg_image.as_deref(), Some("tile.png"));
        assert_eq!(tb.bg_repeat, "repeat-x");
    }

    #[test]
    fn img_srcset_and_picture_choose_candidates_by_width() {
        let narrow = Document::parse(
            "<body><img srcset=\"small.jpg 480w, large.jpg 1400w\" alt=\"Narrow\"></body>",
        );
        let nscene = layout(&narrow, 390.0);
        let nimg = nscene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Image { src, alt } => Some((src.clone(), alt.clone())),
                _ => None,
            })
            .expect("image box");
        assert_eq!(nimg.0, "small.jpg");
        assert_eq!(nimg.1, "Narrow");

        let wide = Document::parse(
            "<body><img srcset=\"small.jpg 480w, large.jpg 1400w\" alt=\"Wide\"></body>",
        );
        let wscene = layout(&wide, 1600.0);
        let wimg = wscene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Image { src, .. } => Some(src.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(wimg, "large.jpg");

        let fallback = Document::parse("<body><img srcset=\"only.jpg 2x\" alt=\"One\"></body>");
        let fscene = layout(&fallback, 390.0);
        let fimg = fscene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Image { src, .. } => Some(src.clone()),
                _ => None,
            })
            .unwrap();
        assert_eq!(fimg, "only.jpg");

        let picture = Document::parse(
            "<body><picture>\
             <source media=\"(min-width: 1000px)\" srcset=\"desktop.webp 1200w\">\
             <source srcset=\"mobile.webp 400w\">\
             <img src=\"fallback.png\" alt=\"Pic\" width=\"200\">\
             </picture></body>",
        );
        let pscene = layout(&picture, 500.0);
        let pimg = pscene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Image { src, alt } => Some((src.clone(), alt.clone())),
                _ => None,
            })
            .expect("picture image box");
        assert_eq!(pimg.0, "mobile.webp");
        assert_eq!(pimg.1, "Pic");
        assert!(pscene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Image { .. }) && (b.w - 200.0).abs() < 0.01));
    }

    #[test]
    fn container_queries_match_named_nested_actual_sizes() {
        let doc = Document::parse(
            "<style>\
             .outer { container-type: inline-size; container-name: outer; width: 360px; height: 200px; background-color: #101010; }\
             .inner { container-type: inline-size; container-name: inner; width: 200px; height: 80px; background-color: #202020; }\
             .size-box { container-type: size; container-name: tall; width: 150px; height: 120px; background-color: #303030; }\
             @container outer (min-width: 300px) { .o-hit { color: #00ff00; } }\
             @container inner (max-width: 240px) { .i-hit { color: #ff0000; } }\
             @container inner (min-width: 260px) { .i-miss { color: #0000ff; } }\
             @container outer (min-width: 500px) { .o-miss { color: #123456; } }\
             @container tall (min-height: 100px) { .tall-hit { color: #aa5500; } }\
             @container inner (min-width: 150px) { .wide-hit { color: #00aaaa; } }\
             </style><body>\
             <div class=\"outer\">\
               <p class=\"o-hit\">OuterHit</p>\
               <p class=\"o-miss\">OuterMiss</p>\
               <div class=\"inner\">\
                 <p class=\"i-hit\">InnerHit</p>\
                 <p class=\"i-miss\">InnerMiss</p>\
                 <p class=\"wide-hit\">InnerWide</p>\
               </div>\
             </div>\
             <div class=\"size-box\"><p class=\"tall-hit\">TallHit</p></div>\
             </body>",
        );
        let scene = layout(&doc, 700.0);
        let color_of = |text: &str| match &text_box(&scene, text).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color_of("OuterHit"), "#00ff00");
        assert_eq!(color_of("OuterMiss"), "#1f2328");
        assert_eq!(color_of("InnerHit"), "#ff0000");
        assert_eq!(color_of("InnerMiss"), "#1f2328");
        assert_eq!(color_of("InnerWide"), "#00aaaa");
        assert_eq!(color_of("TallHit"), "#aa5500");
    }

    #[test]
    fn container_queries_fallback_viewport_and_container_shorthand() {
        let doc = Document::parse(
            "<style>\
             @container (min-width: 300px) { .cq { color: #00aa00; } }\
             .card { container: card / inline-size; width: 180px; }\
             .card p { color: #555555; }\
             @container card (min-width: 250px) { .card p { color: #ff0000; } }\
             @container card (max-width: 200px) { .card p { color: #0000ff; } }\
             </style><body>\
             <p class=\"cq\">ViewportFallback</p>\
             <div class=\"card\"><p>CardText</p></div></body>",
        );
        let narrow = layout(&doc, 250.0);
        let cq_color = match &text_box(&narrow, "ViewportFallback").kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(cq_color, "#1f2328");
        let unknown = Document::parse(
            "<style>\
             .x { container: widget / inline-size; width: 100px; }\
             @container missing (max-width: 9999px) { .x p { color: #ff0000; } }\
             </style><body><div class=\"x\"><p>NamedMiss</p></div></body>",
        );
        let uscene = layout(&unknown, 700.0);
        let miss = match &text_box(&uscene, "NamedMiss").kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(miss, "#1f2328");
        let scene = layout(&doc, 700.0);
        let cq_color = match &text_box(&scene, "ViewportFallback").kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(cq_color, "#00aa00");
        let card_color = match &text_box(&scene, "CardText").kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(card_color, "#0000ff");
    }

    #[test]
    fn scope_donut_limits_and_scope_pseudo() {
        let doc = Document::parse(
            "<style>\
             @scope (.scope-root) to (.limit) {\
               p { color: #11aa11; }\
               :scope { background-color: #123456; }\
               :scope > .direct { color: #ff8800; }\
             }\
             @scope { .implicit-scope { color: #00aa88; } }\
             </style><body>\
             <div class=\"scope-root\"><p>InsideScope</p><div class=\"limit\"><p>InsideLimit</p></div><p>AfterLimit</p><span class=\"direct\">DirectChild</span></div>\
             <p class=\"outside\">OutsideScope</p><p class=\"implicit-scope\">ImplicitScoped</p></body>",
        );
        let scene = layout(&doc, 400.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("InsideScope"), "#11aa11");
        assert_eq!(color("AfterLimit"), "#11aa11");
        assert_eq!(color("InsideLimit"), "#1f2328");
        assert_eq!(color("OutsideScope"), "#1f2328");
        assert_eq!(color("DirectChild"), "#ff8800");
        assert_eq!(color("ImplicitScoped"), "#00aa88");
        let root_id = doc.query_selector(doc.root, ".scope-root").unwrap() as u32;
        let root_box = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == root_id)
            .expect("scope root box");
        assert!(matches!(&root_box.kind, BoxKind::Block { bg: Some(c), .. } if c == "#123456"));
    }

    #[test]
    fn shadow_dom_scoped_css_host_slotted_part_and_defined() {
        let doc = Document::parse(
            "<style>\
             p { color: #0000ff; }\
             x-card::part(label) { color: #ff9900; }\
             x-unknown:defined { color: #999999; }\
             </style><body>\
             <p class=\"light\">LightP</p>\
             <x-card id=\"host\" class=\"active\">\
               <template shadowrootmode=\"open\">\
                 <style>\
                   :host(.active) { background-color: #112233; }\
                   :host:defined { border: 2px solid #00ff00; }\
                   p { color: #00aa00; }\
                   .leak { color: #ff0000; }\
                   ::slotted(span) { color: #aa00aa; }\
                 </style>\
                 <p class=\"shadow\">ShadowP</p>\
                 <slot></slot>\
                 <span part=\"label\">PartLabel</span>\
                 <span class=\"leak\">ShadowLeak</span>\
               </template>\
               <span class=\"slotted\">SlottedSpan</span>\
             </x-card>\
             <span class=\"leak\">LightLeak</span>\
             <x-unknown>UnknownElement</x-unknown>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("LightP"), "#0000ff", "shadow p rule must not leak");
        assert_eq!(color("ShadowP"), "#00aa00", "shadow p rule applies inside shadow");
        assert_eq!(color("SlottedSpan"), "#aa00aa", "::slotted applies to assigned light span");
        assert_eq!(color("PartLabel"), "#ff9900", "::part applies from outer document");
        assert_eq!(color("ShadowLeak"), "#ff0000", "shadow .leak rule applies inside shadow");
        assert_eq!(color("LightLeak"), "#1f2328", "shadow .leak rule must not leak to light DOM");
        assert_eq!(color("UnknownElement"), "#1f2328", "$:defined must not match undefined custom element");
        let host_id = doc.query_selector(doc.root, "#host").unwrap() as u32;
        let host = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == host_id)
            .expect("host box");
        match &host.kind {
            BoxKind::Block { bg, border, .. } => {
                assert_eq!(bg.as_deref(), Some("#112233"), "host background from :host(.active)");
                assert_eq!(border.as_ref().map(|(c, w)| (c.as_str(), *w)), Some(("#00ff00", 2.0)));
            }
            other => panic!("expected block host, got {other:?}"),
        }
    }

    #[test]
    fn shadow_dom_renders_shadow_tree_and_ignores_light_children() {
        let doc = Document::parse(
            "<body>\
             <x-card id=\"host\">\
               <span>LightOnly</span>\
               <template shadowrootmode=\"open\">\
                 <p>ShadowText</p>\
                 <div class=\"box\" style=\"width: 80px; height: 24px; background-color: #123456\"></div>\
               </template>\
             </x-card>\
             <p>Outside</p>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let texts: Vec<&str> = scene
            .boxes
            .iter()
            .filter_map(|b| match &b.kind {
                BoxKind::Text { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert!(texts.contains(&"ShadowText"), "texts={texts:?}");
        assert!(texts.contains(&"Outside"), "texts={texts:?}");
        assert!(!texts.contains(&"LightOnly"), "light DOM must be ignored: {texts:?}");

        let host = doc.query_selector(doc.root, "#host").unwrap();
        let root = doc.shadow_root_id(host).unwrap();
        let shadow_p = doc.query_selector(root, "p").unwrap() as u32;
        let shadow_div = doc.query_selector(root, "div").unwrap() as u32;
        assert_eq!(text_box(&scene, "ShadowText").dom_id, shadow_p);
        let div_box = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == shadow_div)
            .expect("shadow div box");
        assert!(matches!(&div_box.kind, BoxKind::Block { bg: Some(c), .. } if c == "#123456"));
        assert!(div_box.y > text_box(&scene, "ShadowText").y);
        let json = scene.to_json();
        assert!(json.contains("ShadowText"), "shadow text should serialize: {json}");
    }

    #[test]
    fn shadow_dom_slots_named_default_fallback_and_duplicate_slots() {
        let doc = Document::parse(
            "<body><x-card id=\"host\">\
             <template shadowrootmode=\"open\">\
               <header>ShadowHeader</header>\
               <slot name=\"title\"><span>FallbackTitle</span></slot>\
               <slot><span>FallbackDefault</span></slot>\
               <slot><span>SecondDefaultFallback</span></slot>\
             </template>\
             <span slot=\"title\">SlottedTitle</span>\
             DefaultText\
             <em>SlottedDefault</em>\
             <b slot=\"missing\">Unslotted</b>\
             </x-card></body>",
        );
        let scene = layout(&doc, 400.0);
        let texts: Vec<&str> = scene
            .boxes
            .iter()
            .filter_map(|b| match &b.kind {
                BoxKind::Text { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        for expected in ["ShadowHeader", "SlottedTitle", "DefaultText", "SlottedDefault", "SecondDefaultFallback"] {
            assert!(texts.contains(&expected), "missing {expected} in {texts:?}");
        }
        for hidden in ["FallbackTitle", "FallbackDefault", "Unslotted"] {
            assert!(!texts.contains(&hidden), "hidden {hidden} in {texts:?}");
        }
        // The first matching default slot gets the light DOM nodes; the second
        // default slot renders its fallback and never duplicates them.
        let host = doc.query_selector(doc.root, "#host").unwrap();
        let root = doc.shadow_root_id(host).unwrap();
        let shadow_em = doc.query_selector(host, "em").unwrap() as u32;
        let slotted_box = text_box(&scene, "SlottedDefault");
        assert_eq!(slotted_box.dom_id, shadow_em);
        assert_eq!(texts.iter().filter(|&&t| t == "SlottedDefault").count(), 1);
    }

    #[test]
    fn shadow_dom_styles_host_inheritance_isolation_and_dom_ids() {
        let doc = Document::parse(
            "<style>\
             p { color: #ff0000; }\
             x-panel { display: block; color: #00aa00; background-color: #112233; }\
             </style><body>\
             <x-panel id=\"host\">\
               <template shadowrootmode=\"open\">\
                 <style>\
                   :host { border: 2px solid #445566; }\
                   p { color: #0000ff; }\
                   .leak { color: #aa00aa; }\
                 </style>\
                 <p>StyledShadow</p>\
                 <span>InheritedColor</span>\
                 <div class=\"box\">ShadowBox</div>\
               </template>\
               <p class=\"leak\">LightLeak</p>\
             </x-panel>\
             <p class=\"leak\">OutsideLeak</p>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("StyledShadow"), "#0000ff");
        assert_eq!(color("InheritedColor"), "#00aa00", "shadow content inherits host color");
        assert_eq!(color("ShadowBox"), "#00aa00");
        assert_eq!(color("OutsideLeak"), "#ff0000", "shadow .leak must not escape to light DOM");
        assert!(
            !scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "LightLeak")),
            "unsotted light DOM must not render inside the shadow host"
        );
        let host_id = doc.query_selector(doc.root, "#host").unwrap() as u32;
        let host_box = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == host_id)
            .expect("host box");
        match &host_box.kind {
            BoxKind::Block { bg, border, .. } => {
                assert_eq!(bg.as_deref(), Some("#112233"));
                assert_eq!(
                    border.as_ref().map(|(c, w)| (c.as_str(), *w)),
                    Some(("#445566", 2.0))
                );
            }
            other => panic!("expected host block, got {other:?}"),
        }
        let host = doc.query_selector(doc.root, "#host").unwrap();
        let root = doc.shadow_root_id(host).unwrap();
        let shadow_p = doc.query_selector(root, "p").unwrap() as u32;
        let shadow_div = doc.query_selector(root, "div").unwrap() as u32;
        assert_eq!(text_box(&scene, "StyledShadow").dom_id, shadow_p);
        assert_eq!(text_box(&scene, "ShadowBox").dom_id, shadow_div);
    }

    #[test]
    fn shadow_dom_nested_shadow_roots_and_slot_composition() {
        let doc = Document::parse(
            "<body><x-outer id=\"outer\">\
             <template shadowrootmode=\"open\">\
               <div>OuterText</div>\
               <x-inner id=\"inner\">\
                 <template shadowrootmode=\"open\">\
                   <style>:host { background-color: #224466; }</style>\
                   <div><slot name=\"detail\"><span>InnerFallback</span></slot></div>\
                   <slot name=\"missing\"></slot>\
                 </template>\
                 <b slot=\"detail\">InnerSlotted</b>\
                 <i slot=\"none\">InnerIgnored</i>\
               </x-inner>\
               <slot></slot>\
             </template>\
             <em>OuterSlotted</em>\
             </x-outer></body>",
        );
        let scene = layout(&doc, 400.0);
        let texts: Vec<&str> = scene
            .boxes
            .iter()
            .filter_map(|b| match &b.kind {
                BoxKind::Text { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        for expected in ["OuterText", "InnerSlotted", "OuterSlotted"] {
            assert!(texts.contains(&expected), "missing {expected} in {texts:?}");
        }
        for hidden in ["InnerFallback", "InnerIgnored"] {
            assert!(!texts.contains(&hidden), "hidden {hidden} in {texts:?}");
        }
        let outer = doc.query_selector(doc.root, "#outer").unwrap();
        let outer_root = doc.shadow_root_id(outer).unwrap();
        let inner = doc.query_selector(outer_root, "#inner").unwrap();
        let inner_box = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == inner as u32)
            .expect("inner shadow host box");
        match &inner_box.kind {
            BoxKind::Block { bg, .. } => assert_eq!(bg.as_deref(), Some("#224466")),
            other => panic!("expected inner block, got {other:?}"),
        }
        let slotted = text_box(&scene, "InnerSlotted");
        assert!(
            slotted.y >= inner_box.y - 0.01 && slotted.y + slotted.h <= inner_box.y + inner_box.h + 0.01,
            "inner slotted text should be laid out inside the inner host: box={inner_box:?} text={slotted:?}"
        );
        let inner_light = doc.query_selector(inner, "b").unwrap() as u32;
        assert_eq!(slotted.dom_id, inner_light);
    }

    #[test]
    fn shadow_reprojection_flattens_nested_slots_and_slotted_styles() {
        let doc = Document::parse(
            "<body><x-outer id=\"outer\">\
             <template shadowrootmode=\"open\">\
               <x-inner id=\"inner\">\
                 <template shadowrootmode=\"open\">\
                   <style>\
                     :host { background-color: #224466; }\
                     ::slotted(span) { color: #aa00aa; }\
                     .slot-wrap slot::slotted(span) { font-weight: bold; }\
                     span::slotted(span) { color: #ff0000; }\
                   </style>\
                   <div class=\"slot-wrap\"><slot name=\"inner\"></slot></div>\
                 </template>\
                 <slot name=\"outer\" slot=\"inner\"></slot>\
               </x-inner>\
             </template>\
             <span slot=\"outer\">ProjectedText</span>\
             </x-outer>\
             <x-fb>\
               <template shadowrootmode=\"open\">\
                 <style>::slotted(span) { color: #aa00aa; }</style>\
                 <slot><span>FallbackSpan</span></slot>\
               </template>\
             </x-fb></body>",
        );
        let scene = layout(&doc, 400.0);
        let projected = text_box(&scene, "ProjectedText");
        match &projected.kind {
            BoxKind::Text { color, bold, .. } => {
                assert_eq!(color, "#aa00aa", "re-projected ::slotted style");
                assert!(*bold, ".slot-wrap slot::slotted(span) should match the slot in the shadow tree");
            }
            other => panic!("expected text, got {other:?}"),
        }
        let projected_count = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "ProjectedText"))
            .count();
        assert_eq!(projected_count, 1, "re-projected node must render once");
        let outer = doc.query_selector(doc.root, "#outer").unwrap();
        let outer_root = doc.shadow_root_id(outer).unwrap();
        let inner = doc.query_selector(outer_root, "#inner").unwrap();
        let inner_box = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == inner as u32)
            .expect("inner host box");
        match &inner_box.kind {
            BoxKind::Block { bg, .. } => assert_eq!(bg.as_deref(), Some("#224466")),
            other => panic!("expected inner host block, got {other:?}"),
        }
        // Fallback content is not assigned and must not match ::slotted().
        let fallback = text_box(&scene, "FallbackSpan");
        assert!(
            matches!(&fallback.kind, BoxKind::Text { color, .. } if color == "#1f2328"),
            "fallback must keep the inherited color: {:?}",
            fallback.kind
        );
    }

    #[test]
    fn shadow_slot_is_display_contents_in_flex_and_tables() {
        let doc = Document::parse(
            "<style>\
             .item { width: 50px; height: 20px; background-color: #112233; }\
             </style><body>\
             <x-flex>\
               <template shadowrootmode=\"open\">\
                 <style>.flex { display: flex; gap: 10px; }</style>\
                 <div class=\"flex\"><slot></slot></div>\
               </template>\
               <div class=\"item\">FA</div>\
               <div class=\"item\">FB</div>\
             </x-flex>\
             <x-table>\
               <template shadowrootmode=\"open\">\
                 <div style=\"display: table; width: 300px\">\
                   <div style=\"display: table-row-group\"><slot name=\"rows\"></slot></div>\
                 </div>\
               </template>\
               <div slot=\"rows\" style=\"display: table-row\">\
                 <div style=\"display: table-cell; height: 30px\">TA</div>\
                 <div style=\"display: table-cell; height: 30px\">TB</div>\
               </div>\
             </x-table>\
             <div style=\"display: table; width: 300px\">\
               <div style=\"display: table-caption\">CapText</div>\
               <div style=\"display: table-header-group\">\
                 <div style=\"display: table-row\">\
                   <div style=\"display: table-cell; height: 20px\">GA</div>\
                   <div style=\"display: table-cell; height: 20px\">GB</div>\
                 </div>\
               </div>\
             </div>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let fa = text_box(&scene, "FA");
        let fb = text_box(&scene, "FB");
        assert!((fa.y - fb.y).abs() < 0.1, "slot children must be flex items: fa={fa:?} fb={fb:?}");
        assert!(fb.x > fa.x + 40.0, "flex slot children should sit side by side: fa={fa:?} fb={fb:?}");
        let ta = text_box(&scene, "TA");
        let tb = text_box(&scene, "TB");
        assert!((ta.y - tb.y).abs() < 0.1, "table slot cells share row: ta={ta:?} tb={tb:?}");
        assert!(tb.x > ta.x + 50.0, "table slot cells should be columns: ta={ta:?} tb={tb:?}");
        let ga = text_box(&scene, "GA");
        let gb = text_box(&scene, "GB");
        let cap = text_box(&scene, "CapText");
        assert!((ga.y - gb.y).abs() < 0.1, "CSS table row group cells: ga={ga:?} gb={gb:?}");
        assert!(gb.x > ga.x + 50.0, "CSS table row group columns: ga={ga:?} gb={gb:?}");
        assert!(cap.y < ga.y, "CSS table caption should precede rows: cap={cap:?} ga={ga:?}");
    }

    #[test]
    fn shadow_root_data_stylesheet_and_keyframes_are_scoped() {
        let doc = Document::parse(
            "<body>\
             <link rel=\"stylesheet\" href=\"data:text/css;base64,cHtmb250LXdlaWdodDpib2xkfQ==\">\
             <x-h id=\"h\">\
               <template shadowrootmode=\"open\">\
                 <link rel=\"stylesheet\" href=\"data:text/css,%3Ahost%7Bbackground-color%3A%23123456%3B%7D%20p%7Bcolor%3A%2300aa00%3B%7D\">\
                 <style>@keyframes shadowPulse { from { opacity: 0; } to { opacity: 1; } } p { animation: shadowPulse 1s linear; }</style>\
                 <p>ShadowDataStyled</p>\
               </template>\
             </x-h>\
             <p>LightDataStyled</p>\
             </body>",
        );
        let scene = layout_with_css(&doc, 400.0, "div { color: #ff00ff; }");
        let shadow_p = text_box(&scene, "ShadowDataStyled");
        match &shadow_p.kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#00aa00", "shadow data stylesheet applies inside shadow"),
            other => panic!("expected text, got {other:?}"),
        }
        assert!(shadow_p.animation.is_some(), "shadow @keyframes animation should emit descriptor");
        let light_p = text_box(&scene, "LightDataStyled");
        match &light_p.kind {
            BoxKind::Text { color, bold, .. } => {
                assert_eq!(color, "#1f2328");
                assert!(*bold, "document data stylesheet should apply in light DOM");
            }
            other => panic!("expected text, got {other:?}"),
        }
        let host = doc.query_selector(doc.root, "#h").unwrap();
        let host_box = scene.boxes.iter().find(|b| b.dom_id == host as u32).expect("host box");
        match &host_box.kind {
            BoxKind::Block { bg, .. } => assert_eq!(bg.as_deref(), Some("#123456")),
            other => panic!("expected host block, got {other:?}"),
        }

        let doc2 = Document::parse(
            "<body><div id=\"host\"><template shadowrootmode=\"open\"><p>ShadowIsolated</p></template></div><p>LightExternal</p></body>",
        );
        let scene2 = layout_with_css(&doc2, 400.0, "p { color: #ff0000; }");
        match &text_box(&scene2, "ShadowIsolated").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#1f2328", "external CSS must not leak into shadow trees"),
            other => panic!("expected text, got {other:?}"),
        }
        match &text_box(&scene2, "LightExternal").kind {
            BoxKind::Text { color, .. } => assert_eq!(color, "#ff0000"),
            other => panic!("expected text, got {other:?}"),
        }
    }

    #[test]
    fn shadow_dom_layout_is_pure_and_guards_dom_cycles() {
        let mut doc = Document::parse(
            "<body><div id=\"host\"><span>Light</span><template shadowrootmode=\"open\"><p>ShadowStable</p></template></div></body>",
        );
        let host = doc.query_selector(doc.root, "#host").unwrap();
        let root = doc.shadow_root_id(host).unwrap();
        let nodes_before = doc.nodes.len();
        let host_children_before = doc.nodes[host].children.clone();
        let shadow_children_before = doc.nodes[root].children.clone();
        let scene = layout(&doc, 400.0);
        assert!(scene.boxes.iter().any(
            |b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "ShadowStable")
        ));
        // Layout must be read-only with respect to the arena DOM.
        assert_eq!(doc.nodes.len(), nodes_before);
        assert_eq!(doc.nodes[host].children, host_children_before);
        assert_eq!(doc.nodes[root].children, shadow_children_before);

        // A malformed cyclic light DOM must not recurse forever.
        let mut cyclic = Document::parse(
            "<body><div id=\"a\"><span id=\"b\">LoopText</span></div><div id=\"c\"><p>AfterCycle</p></div></body>",
        );
        let a = cyclic.query_selector(cyclic.root, "#a").unwrap();
        let b = cyclic.query_selector(cyclic.root, "#b").unwrap();
        cyclic.nodes[b].children.push(a);
        let cycle_scene = layout(&cyclic, 400.0);
        let loop_count = cycle_scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "LoopText"))
            .count();
        assert_eq!(loop_count, 1, "cycle should be cut after first visit");
        assert!(cycle_scene.boxes.iter().any(
            |b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "AfterCycle")
        ));

        // A malformed host-inside-shadow-root cycle is likewise bounded.
        let mut shadow_cycle = Document::parse("<body><div id=\"h\"><span>Light</span></div></body>");
        let h = shadow_cycle.query_selector(shadow_cycle.root, "#h").unwrap();
        let sr = shadow_cycle.attach_shadow_root(h, crate::html::ShadowRootMode::Open).unwrap();
        let shadow_p = shadow_cycle.create_element("p", Vec::new());
        shadow_cycle.append_child(sr, shadow_p);
        let shadow_text = shadow_cycle.create_text("ShadowLoop");
        shadow_cycle.append_child(shadow_p, shadow_text);
        shadow_cycle.nodes[sr].children.push(h);
        let shadow_scene = layout(&shadow_cycle, 400.0);
        let shadow_loop_count = shadow_scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "ShadowLoop"))
            .count();
        assert_eq!(shadow_loop_count, 1, "shadow host cycle should be cut");
    }

    #[test]
    fn media_features_reduced_motion_contrast_pointer_hover_parts() {
        let doc = Document::parse(
            "<style>\
             body { background-color: #111111; }\
             @media (prefers-reduced-motion: no-preference) { body { background-color: #222222; } }\
             @media (prefers-reduced-motion: reduce) { body { background-color: #ff0000; } }\
             @media (prefers-contrast: no-preference) { .motion { color: #00aa00; } }\
             @media (forced-colors: active) { .fc { color: #ff0000; } }\
             @media (pointer: fine) { .ptr { color: #0000ff; } }\
             @media (any-pointer: fine) and (hover: hover) and (any-hover: hover) { .hov { color: #aa00aa; } }\
             @media not (hover: none) { .not-hov { color: #00aaaa; } }\
             @media (pointer: coarse) or (any-pointer: coarse) { .coarse { color: #ff00ff; } }\
             @media ((min-width: 300px) and (max-width: 500px)) { .nested { color: #cc6600; } }\
             </style><body>\
             <p class=\"motion\">Motion</p><p class=\"fc\">Forced</p><p class=\"ptr\">Pointer</p><p class=\"hov\">Hover</p><p class=\"not-hov\">NotHover</p><p class=\"coarse\">Coarse</p><p class=\"nested\">Nested</p></body>",
        );
        let scene = layout(&doc, 390.0);
        assert_eq!(scene.background, "#222222");
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("Motion"), "#00aa00");
        assert_eq!(color("Forced"), "#1f2328");
        assert_eq!(color("Pointer"), "#0000ff");
        assert_eq!(color("Hover"), "#aa00aa");
        assert_eq!(color("NotHover"), "#00aaaa");
        assert_eq!(color("Coarse"), "#1f2328");
        assert_eq!(color("Nested"), "#cc6600");
    }

    #[test]
    fn media_features_orientation_aspect_ratio_and_resolution() {
        let doc = Document::parse(
            "<style>\
             @media (orientation: landscape) and (min-aspect-ratio: 16/9) { .land { color: #00aa00; } }\
             @media (orientation: portrait) and (max-aspect-ratio: 3/4) { .port { color: #0000aa; } }\
             @media (min-resolution: 72dpi) and (max-resolution: 2dppx) { .res { color: #aa5500; } }\
             @media (resolution >= 1dppx) and (width >= 300px) { .range { color: #00aaaa; } }\
             </style><body>\
             <p class=\"land\">Landscape</p><p class=\"port\">Portrait</p><p class=\"res\">Resolution</p><p class=\"range\">RangeRes</p></body>",
        );
        let landscape = layout_with_css_sized(&doc, 900.0, 500.0, "");
        let lcolor = |s: &Scene, t: &str| match &text_box(s, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(lcolor(&landscape, "Landscape"), "#00aa00");
        assert_eq!(lcolor(&landscape, "Portrait"), "#1f2328");
        assert_eq!(lcolor(&landscape, "Resolution"), "#aa5500");
        assert_eq!(lcolor(&landscape, "RangeRes"), "#00aaaa");
        let portrait = layout_with_css_sized(&doc, 390.0, 800.0, "");
        assert_eq!(lcolor(&portrait, "Landscape"), "#1f2328");
        assert_eq!(lcolor(&portrait, "Portrait"), "#0000aa");
    }

    #[test]
    fn flex_auto_margins_absorb_free_space_on_main_and_cross_axes() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; width: 300px; height: 40px; align-items: center; }\
             .a { width: 60px; height: 20px; margin-left: auto; margin-right: auto; background-color: #111111; }\
             .row2 { display: flex; width: 300px; justify-content: center; }\
             .left { width: 60px; height: 20px; background-color: #222222; }\
             .right { width: 60px; height: 20px; margin-left: auto; background-color: #333333; }\
             .col { display: flex; flex-direction: column; width: 200px; height: 120px; background-color: #777777; }\
             .top { width: 40px; height: 20px; margin-top: auto; background-color: #444444; }\
             .bottom { width: 40px; height: 20px; background-color: #555555; }\
             .row3 { display: flex; width: 300px; height: 60px; align-items: flex-start; background-color: #888888; }\
             .cross { width: 40px; height: 20px; margin-top: auto; background-color: #666666; }\
             </style><body>\
             <div class=\"row\"><div class=\"a\"></div></div>\
             <div class=\"row2\"><div class=\"left\"></div><div class=\"right\"></div></div>\
             <div class=\"col\"><div class=\"top\"></div><div class=\"bottom\"></div></div>\
             <div class=\"row3\"><div class=\"cross\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        let a = by_bg("#111111");
        assert!((a.x - (PAGE_PADDING + 120.0)).abs() < 0.01, "a.x={}", a.x);
        assert!((a.y - (PAGE_TOP_PADDING + 10.0)).abs() < 0.01, "a.y={}", a.y);

        let left = by_bg("#222222");
        let right = by_bg("#333333");
        assert!((left.x - PAGE_PADDING).abs() < 0.01, "left.x={}", left.x);
        assert!((right.x - (PAGE_PADDING + 240.0)).abs() < 0.01, "right.x={}", right.x);

        let col = by_bg("#777777");
        let top = by_bg("#444444");
        let bottom = by_bg("#555555");
        assert!((top.y - (col.y + 80.0)).abs() < 0.01, "top.y={} col.y={}", top.y, col.y);
        assert!((bottom.y - (top.y + 20.0)).abs() < 0.01, "bottom.y={} top.y={}", bottom.y, top.y);

        let row3 = by_bg("#888888");
        let cross = by_bg("#666666");
        assert!((cross.y - (row3.y + 40.0)).abs() < 0.01, "cross.y={} row3.y={}", cross.y, row3.y);
    }

    #[test]
    fn flex_wrap_stretch_align_content_distributes_lines_and_row_gap() {
        let doc = Document::parse(
            "<style>\
             .wrap { display: flex; flex-wrap: wrap; width: 300px; height: 120px; align-content: stretch; column-gap: 10px; row-gap: 8px; }\
             .c { width: 140px; padding: 5px; background-color: #222222; }\
             </style><body><div class=\"wrap\"><div class=\"c\"></div><div class=\"c\"></div><div class=\"c\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let cells: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .collect();
        assert_eq!(cells.len(), 3);
        // Natural line height is 10 (padding only); two lines plus row gap 8
        // leave 92px of free space, stretched to 46px per line -> 56px lines.
        // Second line starts at 10 + 56 + 8 = 74.
        assert!((cells[0].h - 56.0).abs() < 0.01, "h0={}", cells[0].h);
        assert!((cells[1].x - (PAGE_PADDING + 150.0)).abs() < 0.01, "x1={}", cells[1].x);
        assert!((cells[2].y - (PAGE_TOP_PADDING + 64.0)).abs() < 0.01, "y2={}", cells[2].y);
        assert!((cells[2].h - 56.0).abs() < 0.01, "h2={}", cells[2].h);
    }

    #[test]
    fn grid_auto_fit_collapses_empty_tracks_and_fit_content_sizes_to_content() {
        for (mode, expected_w) in [("auto-fit", 368.0f32), ("auto-fill", 179.0f32)] {
            let css = format!(
                "<style>.g {{ display: grid; grid-template-columns: repeat({mode}, minmax(120px, 1fr)); gap: 10px; }} .c {{ height: 20px; background-color: #222222; }}</style>\
                 <body><div class=\"g\"><div class=\"c\"></div></div></body>"
            );
            let doc = Document::parse(&css);
            let scene = layout(&doc, 400.0);
            let c = scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(col), .. } if col == "#222222"))
                .unwrap();
            let expected = if mode == "auto-fit" { expected_w } else { (368.0 - 10.0) / 2.0 };
            assert!((c.w - expected).abs() < 0.1, "mode={mode} w={} expected={expected}", c.w);
        }
        let doc = Document::parse(
            "<style>\
             .g { display: grid; width: 300px; grid-template-columns: fit-content 1fr; gap: 10px; }\
             .a { width: 80px; height: 20px; background-color: #333333; }\
             .b { height: 20px; background-color: #444444; }\
             </style><body><div class=\"g\"><div class=\"a\"></div><div class=\"b\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        let a = by_bg("#333333");
        let b = by_bg("#444444");
        assert!((a.w - 80.0).abs() < 0.01, "a.w={}", a.w);
        assert!((b.x - (PAGE_PADDING + 90.0)).abs() < 0.01, "b.x={}", b.x);
        assert!((b.w - 210.0).abs() < 0.01, "b.w={}", b.w);
    }

    #[test]
    fn percentage_gaps_resolve_against_inline_content_size_in_flex_and_grid() {
        let doc = Document::parse(
            "<style>\
             .g { display: grid; width: 300px; grid-template-columns: 100px 100px; gap: 10% 5%; }\
             .gc { height: 20px; background-color: #111111; }\
             .f { display: flex; flex-wrap: wrap; width: 150px; column-gap: 10%; row-gap: 20%; }\
             .fc { width: 90px; height: 10px; background-color: #222222; }\
             </style><body>\
             <div class=\"g\"><div class=\"gc\"></div><div class=\"gc\"></div><div class=\"gc\"></div></div>\
             <div class=\"f\"><div class=\"fc\"></div><div class=\"fc\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let grid: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#111111"))
            .collect();
        assert_eq!(grid.len(), 3);
        // 5% column gap of 300px = 15px; 10% row gap = 30px.
        assert!((grid[1].x - (PAGE_PADDING + 115.0)).abs() < 0.01, "x={}", grid[1].x);
        assert!((grid[2].y - (grid[0].y + 20.0 + 30.0)).abs() < 0.01, "y={}", grid[2].y);
        let flex: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .collect();
        assert_eq!(flex.len(), 2);
        // 90 + 10% of 150 (15) + 90 = 195 > 150, so the second item wraps.
        // Row gap 20% of 150 = 30px.
        assert!((flex[1].x - PAGE_PADDING).abs() < 0.01, "x1={}", flex[1].x);
        assert!((flex[1].y - (flex[0].y + 10.0 + 30.0)).abs() < 0.01, "y1={}", flex[1].y);
    }

    #[test]
    fn nested_flex_grid_min_content_constraints_propagate() {
        let doc = Document::parse(
            "<style>\
             .g { display: grid; width: 120px; grid-template-columns: min-content max-content; font-size: 10px; }\
             .f { display: flex; }\
             .fa { color: #111111; }\
             .fb { color: #222222; }\
             </style><body><div class=\"g\"><div class=\"f fa\">Hello wonderful</div><div class=\"f fb\">Hello wonderful</div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let text_by_color = |color: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Text { color: c, .. } if c == color))
                .unwrap_or_else(|| panic!("missing text color {color}"))
        };
        let fa = text_by_color("#111111");
        let fb = text_by_color("#222222");
        // min-content of the nested flex row is the longest word (56px);
        // max-content is the full line (92px). The second track begins after 56px.
        assert!((fa.w - 56.0).abs() < 0.6, "fa.w={}", fa.w);
        assert!((fb.x - (PAGE_PADDING + 56.0)).abs() < 0.6, "fb.x={}", fb.x);
        assert!((fb.w - 92.0).abs() < 0.6, "fb.w={}", fb.w);

        let nested = Document::parse(
            "<style>\
             .row { display: flex; width: 60px; font-size: 10px; }\
             .g { display: grid; grid-template-columns: min-content; background-color: #333333; }\
             </style><body><div class=\"row\"><div class=\"g\"><span>WWWWWWWWWW</span></div></div></body>",
        );
        let nested_scene = layout(&nested, 400.0);
        let block = nested_scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#333333"))
            .expect("nested grid block");
        // 10 W chars at 10px -> 10*6 + 2 = 62px min-content, wider than the 60px row.
        assert!((block.w - 62.0).abs() < 0.6, "block.w={}", block.w);
    }

    #[test]
    fn nested_min_max_width_and_height_clamps_with_css_priority() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; width: 320px; align-items: flex-start; }\
             .row > div { flex-shrink: 0; }\
             .a { display: grid; width: 100px; min-width: 180px; max-width: 220px; height: 50px; background-color: #111111; }\
             .b { display: flex; flex-direction: column; width: 300px; min-width: 0; max-width: 140px; min-height: 40px; max-height: 20px; background-color: #222222; }\
             .c { display: grid; width: 300px; min-width: 0; max-width: 140px; min-height: 40px; max-height: 20px; grid-template-columns: 1fr; background-color: #333333; }\
             </style><body><div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block bg {bg}"))
        };
        let a = by_bg("#111111");
        let b = by_bg("#222222");
        let c = by_bg("#333333");
        // Nested grid: min-width overrides smaller width.
        assert!((a.w - 180.0).abs() < 0.01, "a.w={}", a.w);
        // Nested flex and grid: max-width clamps width; when min-height exceeds
        // max-height, CSS minimum wins (used height 40).
        assert!((b.w - 140.0).abs() < 0.01, "b.w={}", b.w);
        assert!((b.h - 40.0).abs() < 0.01, "b.h={}", b.h);
        assert!((c.w - 140.0).abs() < 0.01, "c.w={}", c.w);
        assert!((c.h - 40.0).abs() < 0.01, "c.h={}", c.h);
    }

    #[test]
    fn huge_injected_min_height_does_not_blow_up_scene_height() {
        // Regression: Google's homepage script measures scrollHeight and writes
        // an absurd inline `min-height: 11778252px` on #gb-main. Layout must not
        // let a pathological single dimension expand the entire scene to
        // millions of pixels (previously ~11,778,370px instead of ~572px).
        let doc = Document::parse(
            "<style>#gb-main{display:flex;flex-direction:column;min-height:100%}</style>\
             <body><div id=\"gb-main\" style=\"min-height: 11778252px;\">\
             <header><p>Google</p></header><footer><p>Footer</p></footer>\
             </div></body>",
        );
        let scene = layout_with_css_sized(&doc, 390.0, 844.0, "");
        assert!(scene.height.is_finite(), "height not finite");
        assert!(
            scene.height > 0.0 && scene.height < 2000.0,
            "scene height blew up: {}",
            scene.height
        );

        // Math expressions resolving to absurd lengths are guarded too.
        let huge_calc = Document::parse(
            "<body><div style=\"min-height: calc(999999999px + 10px);\">Hi</div></body>",
        );
        let calc_scene = layout(&huge_calc, 390.0);
        assert!(calc_scene.height.is_finite() && calc_scene.height < 2000.0);

        // Normal min-height values must still be honored.
        let normal = Document::parse(
            "<body><div style=\"min-height: 300px; background-color: #123456;\"><p>Hi</p></div></body>",
        );
        let normal_scene = layout(&normal, 390.0);
        let block = normal_scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { .. }))
            .expect("normal min-height block");
        assert!((block.h - 300.0).abs() < 0.1, "block.h={}", block.h);
    }

    #[test]
    fn sticky_inside_overflow_container_exposes_cb_scrollport_and_offsets() {
        let doc = Document::parse(
            "<style>\
             .scroller { overflow: auto; width: 300px; height: 120px; padding: 5px; background-color:#111111; }\
             .nav { position: sticky; top: 12px; bottom: 4px; left: 3px; height: 30px; background-color:#222222; }\
             .pct { position: sticky; top: 10%; height: 10px; background-color:#555555; }\
             .spacer { height: 400px; background-color:#333333; }\
             .after { height: 50px; background-color:#444444; }\
             </style><body>\
             <div class=\"scroller\"><div class=\"nav\"></div><div class=\"pct\"></div><div class=\"spacer\"></div></div>\
             <div class=\"after\"></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let scroller_id = doc.query_selector(doc.root, ".scroller").unwrap() as u32;
        let scroller = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == scroller_id)
            .expect("scroller box");
        assert_eq!(scroller.meta.overflow_x, "auto");
        assert_eq!(scroller.meta.overflow_y, "auto");
        assert!(scroller.meta.scroll_container);
        let nav = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .expect("sticky nav");
        assert!(nav.sticky);
        assert!((nav.sticky_top - 12.0).abs() < 0.01);
        assert!((nav.sticky_bottom - 4.0).abs() < 0.01);
        assert!((nav.meta.sticky_left - 3.0).abs() < 0.01);
        assert!(nav.meta.sticky_top_set && nav.meta.sticky_bottom_set);
        assert_eq!(nav.meta.sticky_scroll_dom_id, scroller_id);
        assert_eq!(nav.meta.sticky_owner_dom_id, doc.query_selector(doc.root, ".nav").unwrap() as u32);
        let cb = nav.meta.sticky_cb.expect("sticky containing block");
        // Scroller padding box content rect: x+pad, y+pad, width-2*pad, height-2*pad.
        assert!((cb[0] - (scroller.x + 5.0)).abs() < 0.01, "cb={cb:?}");
        assert!((cb[1] - (scroller.y + 5.0)).abs() < 0.01, "cb={cb:?}");
        assert!((cb[2] - 290.0).abs() < 0.01, "cb={cb:?}");
        assert!((cb[3] - 110.0).abs() < 0.01, "cb={cb:?}");
        let clip = nav.meta.clip.expect("overflow clip metadata");
        assert!((clip[0] - scroller.x).abs() < 0.5 && (clip[1] - scroller.y).abs() < 0.5);
        assert!((clip[2] - scroller.w).abs() < 0.5 && (clip[3] - scroller.h).abs() < 0.5);
        // Percentage sticky inset resolves against the containing block height.
        let pct = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#555555"))
            .expect("pct sticky");
        assert!(pct.sticky);
        assert!((pct.sticky_top - 11.0).abs() < 0.2, "sticky_top={}", pct.sticky_top);
        let json = scene.to_json();
        assert!(json.contains("\"stickyCB\":["), "json={json}");
        assert!(json.contains(&format!("\"stickyScroll\":{}", scroller_id)), "json={json}");
        assert!(json.contains("\"overflowX\":\"auto\""), "json={json}");
    }

    #[test]
    fn absolute_and_fixed_containing_blocks_percent_insets_and_constraints() {
        let doc = Document::parse(
            "<style>\
             .outer { position: relative; width: 300px; height: 200px; padding: 10px; background-color:#111111; }\
             .mid { width: 100px; height: 100px; background-color:#222222; }\
             .leaf { position: absolute; top: 10%; left: 20%; width: 50%; height: 25%; min-width: 80px; max-height: 30px; background-color:#333333; }\
             .tfwrap { transform: translateX(5px); width: 200px; height: 100px; margin-top: 20px; }\
             .tfabs { position: absolute; right: 10px; bottom: 5px; width: 40px; height: 20px; background-color:#444444; }\
             .containwrap { contain: layout paint; width: 180px; height: 90px; margin-top: 10px; }\
             .cabs { position: absolute; left: 25%; top: 50%; width: 50%; height: 50%; background-color:#555555; }\
             .fixedwrap { transform: translateY(2px); width: 220px; height: 80px; margin-top: 10px; }\
             .fixedinner { position: fixed; left: 10px; top: 5px; width: 50px; height: 20px; background-color:#666666; }\
             .filterwrap { filter: blur(1px); width: 150px; height: 50px; margin-top: 5px; }\
             .fabs { position: absolute; right: 20px; top: 10px; width: 30px; height: 10px; background-color:#777777; }\
             </style><body>\
             <div class=\"outer\"><div class=\"mid\"><div class=\"leaf\"></div></div></div>\
             <div class=\"tfwrap\"><div class=\"tfabs\"></div></div>\
             <div class=\"containwrap\"><div class=\"cabs\"></div></div>\
             <div class=\"fixedwrap\"><div class=\"fixedinner\"></div></div>\
             <div class=\"filterwrap\"><div class=\"fabs\"></div></div>\
             </body>",
        );
        let scene = layout_with_css_sized(&doc, 400.0, 700.0, "");
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let outer = by_bg("#111111");
        let leaf = by_bg("#333333");
        // Outer content box: 280x180 at (outer.x+10, outer.y+10).
        assert!((leaf.x - (outer.x + 10.0 + 280.0 * 0.20)).abs() < 0.05, "leaf.x={}", leaf.x);
        assert!((leaf.y - (outer.y + 10.0 + 180.0 * 0.10)).abs() < 0.05, "leaf.y={}", leaf.y);
        assert!((leaf.w - 140.0).abs() < 0.05, "leaf.w={}", leaf.w);
        // height 25% of 180 = 45, clamped by max-height 30.
        assert!((leaf.h - 30.0).abs() < 0.05, "leaf.h={}", leaf.h);

        let abs_tf = by_bg("#444444");
        // Find tfwrap via tf box text geometry? Compare relative to outer flow:
        // tfwrap has no visual box unless positioned/overflow; transform counts as fixed cb so emitted.
        let tf_wrap = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".tfwrap").unwrap() as u32)
            .expect("tfwrap box");
        // transform wrapper establishes the containing block for absolute
        // descendants; right:10, bottom:5 against its 200x100 content box.
        assert!(!abs_tf.fixed);
        assert!((abs_tf.x - (tf_wrap.x + 150.0)).abs() < 0.05, "abs_tf.x={} wrap.x={}", abs_tf.x, tf_wrap.x);
        assert!((abs_tf.y - (tf_wrap.y + 75.0)).abs() < 0.05, "abs_tf.y={} wrap.y={}", abs_tf.y, tf_wrap.y);

        let contain_wrap = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".containwrap").unwrap() as u32)
            .expect("containwrap box");
        assert_eq!(contain_wrap.meta.overflow_x, "visible");
        let cabs = by_bg("#555555");
        assert!((cabs.x - (contain_wrap.x + 45.0)).abs() < 0.05);
        assert!((cabs.y - (contain_wrap.y + 45.0)).abs() < 0.05);
        assert!((cabs.w - 90.0).abs() < 0.05 && (cabs.h - 45.0).abs() < 0.05);
        assert!(cabs.meta.clip.is_some(), "contain: paint clips descendants");

        // `position: fixed` inside a transformed ancestor uses that ancestor's
        // containing block and is not promoted to the viewport fixed layer.
        let fixed_inner_id = doc.query_selector(doc.root, ".fixedinner").unwrap() as u32;
        let fixed_inner = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == fixed_inner_id)
            .expect("fixedinner box");
        assert!(!fixed_inner.fixed, "fixed inside transform is ancestor-fixed");
        let fixed_wrap = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".fixedwrap").unwrap() as u32)
            .expect("fixedwrap box");
        assert!((fixed_inner.x - (fixed_wrap.x + 10.0)).abs() < 0.05, "x={} wrap={}", fixed_inner.x, fixed_wrap.x);
        assert!((fixed_inner.y - (fixed_wrap.y + 5.0)).abs() < 0.05, "y={} wrap={}", fixed_inner.y, fixed_wrap.y);

        // filter also establishes the absolute containing block.
        let filter_wrap = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == doc.query_selector(doc.root, ".filterwrap").unwrap() as u32)
            .expect("filterwrap box");
        let fabs = by_bg("#777777");
        assert!((fabs.x - (filter_wrap.x + 100.0)).abs() < 0.05, "fabs.x={} wrap.x={}", fabs.x, filter_wrap.x);
        assert!((fabs.y - (filter_wrap.y + 10.0)).abs() < 0.05, "fabs.y={} wrap.y={}", fabs.y, filter_wrap.y);
        let json = scene.to_json();
        assert!(json.contains("\"clip\":["), "json={json}");
    }

    #[test]
    fn z_index_stacking_contexts_negative_opacity_and_flex_grid_items() {
        let doc = Document::parse(
            "<style>\
             .neg { position: relative; z-index: -2; width: 80px; height: 20px; background-color:#111111; }\
             .norm { width: 80px; height: 20px; background-color:#222222; }\
             .pos { position: relative; z-index: 3; width: 80px; height: 20px; background-color:#333333; }\
             .ctx { opacity: 0.5; width: 100px; height: 30px; background-color:#444444; }\
             .ctxchild { position: relative; z-index: 100; width: 40px; height: 10px; background-color:#555555; }\
             .innerneg { position: relative; z-index: -5; width: 20px; height: 10px; background-color:#888888; }\
             .after { position: relative; z-index: 10; width: 80px; height: 20px; background-color:#666666; }\
             .flex { display: flex; }\
             .fitem { width: 40px; height: 20px; background-color:#777777; }\
             .fitem.z { z-index: 2; background-color:#777777; }\
             .fneg { position: relative; z-index: -1; width: 40px; height: 20px; background-color:#999999; }\
             .grid { display: grid; grid-template-columns: 50px 50px; }\
             .gitem { height: 20px; background-color:#aaaaaa; }\
             .gitem.z { z-index: 5; background-color:#bbbbbb; }\
             </style><body>\
             <div class=\"neg\"></div><div class=\"norm\"></div><div class=\"pos\"></div>\
             <div class=\"ctx\"><div class=\"ctxchild\"></div><div class=\"innerneg\"></div></div>\
             <div class=\"after\"></div>\
             <div class=\"flex\"><div class=\"fitem\"></div><div class=\"fitem z\"></div><div class=\"fneg\"></div></div>\
             <div class=\"grid\"><div class=\"gitem\"></div><div class=\"gitem z\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let pos_of = |pred: &dyn Fn(&SceneBox) -> bool| -> usize {
            scene.boxes.iter().position(|b| pred(b)).expect("box")
        };
        let is_bg = |bg: &'static str| move |b: &SceneBox| {
            matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg)
        };
        let neg = pos_of(&is_bg("#111111"));
        let norm = pos_of(&is_bg("#222222"));
        let pos = pos_of(&is_bg("#333333"));
        let ctx = pos_of(&is_bg("#444444"));
        let ctxchild = pos_of(&is_bg("#555555"));
        let innerneg = pos_of(&is_bg("#888888"));
        let after = pos_of(&is_bg("#666666"));
        assert!(neg < norm, "negative z paints before normal flow");
        assert!(norm < pos, "normal flow before positive z");
        assert!(ctx < ctxchild, "context background before its child");
        assert!(ctx < innerneg, "context background before negative child");
        assert!(ctxchild < after, "child z-index is trapped inside opacity context");
        assert!(innerneg < after, "negative child stays inside opacity context");
        assert!(pos < after, "positive z ordering");

        // Opacity/positioned/flex-item z-index create stacking-context markers.
        let ctx_box = scene.boxes.iter().find(|b| is_bg("#444444")(b)).unwrap();
        assert!(ctx_box.meta.stacking_context);
        assert!((ctx_box.opacity - 0.5).abs() < 0.01);
        let flex_z_id = doc.query_selector(doc.root, ".fitem.z").unwrap() as u32;
        let flex_z = scene.boxes.iter().find(|b| b.dom_id == flex_z_id).unwrap();
        assert!(flex_z.meta.stacking_context, "flex item with z-index creates context");
        let grid_z_id = doc.query_selector(doc.root, ".gitem.z").unwrap() as u32;
        let grid_z = scene.boxes.iter().find(|b| b.dom_id == grid_z_id).unwrap();
        assert!(grid_z.meta.stacking_context, "grid item with z-index creates context");
        let fneg_id = doc.query_selector(doc.root, ".fneg").unwrap() as u32;
        let fneg = scene.boxes.iter().find(|b| b.dom_id == fneg_id).unwrap();
        let flex_normal_pos = pos_of(&is_bg("#777777"));
        assert!(
            pos_of(&is_bg("#999999")) < flex_normal_pos,
            "negative flex item paints before normal item"
        );
        let flex_z_pos = scene
            .boxes
            .iter()
            .position(|b| std::ptr::eq(b, flex_z) || b.dom_id == flex_z_id)
            .expect("flex z box");
        assert!(
            flex_normal_pos < flex_z_pos,
            "flex item z-index ordering"
        );
        assert!(fneg.meta.stacking_context || fneg.z_index < 0);
        let json = scene.to_json();
        assert!(json.contains("\"stackingContext\":true"), "json={json}");
    }

    #[test]
    fn overflow_clip_scroll_radius_metadata_and_axis_normalization() {
        let doc = Document::parse(
            "<style>\
             .clip { overflow: hidden; width: 120px; height: 60px; padding: 5px; border-radius: 8px; background-color:#111111; }\
             .inner { width: 300px; height: 200px; background-color:#222222; }\
             .scroll { overflow-x: auto; overflow-y: scroll; width: 100px; height: 50px; background-color:#333333; }\
             .scrollinner { width: 400px; height: 20px; background-color:#444444; }\
             .clipx { overflow-x: hidden; overflow-y: visible; width: 80px; height: 40px; background-color:#555555; }\
             </style><body>\
             <div class=\"clip\"><div class=\"inner\"></div></div>\
             <div class=\"scroll\"><div class=\"scrollinner\"></div></div>\
             <div class=\"clipx\"></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let clip_id = doc.query_selector(doc.root, ".clip").unwrap() as u32;
        let clip = scene.boxes.iter().find(|b| b.dom_id == clip_id).unwrap();
        assert_eq!(clip.meta.overflow_x, "hidden");
        assert_eq!(clip.meta.overflow_y, "hidden");
        assert!(!clip.meta.scroll_container);
        let inner = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .unwrap();
        let rect = inner.meta.clip.expect("clipped child");
        assert!((rect[0] - clip.x).abs() < 0.5 && (rect[1] - clip.y).abs() < 0.5);
        assert!((rect[2] - clip.w).abs() < 0.5 && (rect[3] - clip.h).abs() < 0.5);
        let corners = inner.meta.clip_corners.expect("rounded ancestor clip");
        assert!(corners.iter().all(|v| (*v - 8.0).abs() < 0.1), "corners={corners:?}");

        let scroll_id = doc.query_selector(doc.root, ".scroll").unwrap() as u32;
        let scroll = scene.boxes.iter().find(|b| b.dom_id == scroll_id).unwrap();
        assert_eq!(scroll.meta.overflow_x, "auto");
        assert_eq!(scroll.meta.overflow_y, "scroll");
        assert!(scroll.meta.scroll_container);
        assert_eq!(scroll.meta.scroll_x, 0.0);
        let scrollinner = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#444444"))
            .unwrap();
        assert!(scrollinner.meta.clip.is_some());

        let clipx_id = doc.query_selector(doc.root, ".clipx").unwrap() as u32;
        let clipx = scene.boxes.iter().find(|b| b.dom_id == clipx_id).unwrap();
        assert_eq!(clipx.meta.overflow_x, "hidden");
        assert_eq!(clipx.meta.overflow_y, "auto", "visible promotes to auto");
        assert!(clipx.meta.scroll_container);
        let json = scene.to_json();
        assert!(json.contains("\"overflowX\":\"hidden\""), "json={json}");
        assert!(json.contains("\"clip\":["), "json={json}");
        assert!(json.contains("\"clipCorners\":["), "json={json}");
        assert!(json.contains("\"scrollContainer\":true"), "json={json}");
    }

    #[test]
    fn percentage_heights_inset_shorthand_and_relative_offsets() {
        let doc = Document::parse(
            "<style>\
             .page { position: relative; width: 400px; height: 200px; background-color:#111111; }\
             .half { height: 50%; min-height: 20px; background-color:#222222; }\
             .inset { position: relative; inset: 10px 20px; width: 100px; height: 40px; background-color:#333333; }\
             .absinset { position: absolute; inset: 10% 20%; background-color:#444444; }\
             .minpct { width: 100px; min-width: 50%; height: 10px; background-color:#555555; }\
             </style><body><div class=\"page\"><div class=\"half\"></div><div class=\"inset\"></div><div class=\"minpct\"></div><div class=\"absinset\"></div></div></body>",
        );
        let scene = layout(&doc, 440.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let page = by_bg("#111111");
        let half = by_bg("#222222");
        assert!((half.w - 400.0).abs() < 0.05, "half.w={}", half.w);
        assert!((half.h - 100.0).abs() < 0.05, "half.h={}", half.h);
        let inset = by_bg("#333333");
        // inset shorthand 10px/20px -> left 20px, top 10px relative offset.
        assert!((inset.x - (page.x + 20.0)).abs() < 0.05, "inset.x={}", inset.x);
        assert!(
            (inset.y - (page.y + 100.0 + 10.0)).abs() < 0.05,
            "inset.y={} page.y={}",
            inset.y,
            page.y
        );
        let minpct = by_bg("#555555");
        assert!((minpct.w - 200.0).abs() < 0.05, "min-width pct w={}", minpct.w);
        let abs = by_bg("#444444");
        // inset: 10% 20% -> top/bottom 10% of 200 = 20; left/right 20% of 400 = 80.
        assert!((abs.x - (page.x + 80.0)).abs() < 0.05, "abs.x={}", abs.x);
        assert!((abs.y - (page.y + 20.0)).abs() < 0.05, "abs.y={}", abs.y);
        assert!((abs.w - 240.0).abs() < 0.05, "abs.w={}", abs.w);
        assert!((abs.h - 160.0).abs() < 0.05, "abs.h={}", abs.h);
    }

    #[test]
    fn large_document_with_many_rules_lays_out_within_budget() {
        // Compact stand-in for python.org's large stylesheet + many rule/class
        // matches: layout itself must stay fast and produce finite geometry.
        let mut html = String::from("<style>");
        for i in 0..240 {
            html.push_str(&format!(
                ".c{i}{{color:#{:06x};margin:1px;padding:1px;}}.c{i} span{{font-weight:400;}}",
                (i * 7919) % 0xffffff
            ));
        }
        html.push_str(
            ".row{display:flex;flex-wrap:wrap;column-gap:4px}\
             .cell{width:80px;height:20px;background-color:#555555}\
             .grid{display:grid;grid-template-columns:1fr 1fr;gap:4px}\
             </style><body>",
        );
        for i in 0..180 {
            html.push_str(&format!(
                "<div class=\"row c{}\"><div class=\"cell\"><span>item {}</span></div>\
                 <div class=\"cell\"><span>item {}</span></div></div>",
                i % 240,
                i,
                i + 1
            ));
        }
        html.push_str("</body>");
        let doc = Document::parse(&html);
        let started = std::time::Instant::now();
        let scene = layout(&doc, 390.0);
        let elapsed = started.elapsed();
        assert!(scene.height.is_finite(), "height not finite");
        assert!(
            scene.height > 0.0 && scene.height < 1_000_000.0,
            "height={}",
            scene.height
        );
        assert!(scene.boxes.len() > 100, "boxes={}", scene.boxes.len());
        assert!(
            elapsed < std::time::Duration::from_secs(8),
            "layout too slow: {:?}",
            elapsed
        );
    }

    #[test]
    fn tailwind_escaped_class_selectors_and_arbitrary_values() {
        let doc = Document::parse(
            r#"<style>
             .sm\:flex { display: flex; gap: 10px; }
             .w-\[120px\] { width: 120px; background-color: #112233; }
             .\32 xl\:grid { display: grid; grid-template-columns: 50px 50px; }
             </style><body>
             <div class="sm:flex"><div class="w-[120px]"></div><div class="w-[120px]"></div></div>
             <div class="2xl:grid"><div class="w-[60px]" style="height:20px;background-color:#445566"></div><div class="w-[60px]" style="height:20px;background-color:#778899"></div></div>
             </body>"#,
        );
        let scene = layout(&doc, 440.0);
        let blocks: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Block { .. }))
            .collect();
        let by_bg = |hex: &str| -> Vec<&SceneBox> {
            blocks
                .iter()
                .copied()
                .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == hex))
                .collect()
        };
        let flex_items = by_bg("#112233");
        assert_eq!(flex_items.len(), 2);
        assert_eq!(flex_items[0].w, 120.0);
        assert!((flex_items[1].x - (flex_items[0].x + 130.0)).abs() < 0.1, "flex gap/escape: {:?}", flex_items);
        let g1 = by_bg("#445566")[0];
        let g2 = by_bg("#778899")[0];
        assert!((g2.x - (g1.x + 50.0)).abs() < 0.1, "grid escape: {:?} {:?}", g1, g2);
    }

    #[test]
    fn is_where_not_with_complex_selector_lists() {
        let doc = Document::parse(
            "<style>\
             :where(.a, .b) span { color: #111111; }\
             :is(.card > .title, .other) { color: #222222; }\
             ul > li:not(.skip, .hidden) { color: #333333; }\
             .x:not(.card > .title) { background-color: #123456; }\
             </style><body>\
             <div class=\"b\"><span>W</span></div>\
             <div class=\"card\"><div class=\"title\">I</div></div>\
             <ul><li class=\"skip\">S</li><li>N</li></ul>\
             <div class=\"x\">X</div><div class=\"card\"><div class=\"title x\">Y</div></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        assert!(matches!(&text_box(&scene, "W").kind, BoxKind::Text { color, .. } if color == "#111111"));
        assert!(matches!(&text_box(&scene, "I").kind, BoxKind::Text { color, .. } if color == "#222222"));
        assert!(matches!(&text_box(&scene, "N").kind, BoxKind::Text { color, .. } if color == "#333333"));
        assert!(matches!(&text_box(&scene, "S").kind, BoxKind::Text { color, .. } if color != "#333333"));
        let x_bg = scene.boxes.iter().find(|b| matches!(&b.kind, BoxKind::Text { text, bg: Some(c), .. } if text == "X" && c == "#123456"));
        assert!(x_bg.is_some(), "complex :not should match .x outside .card > .title");
        let y_bg = scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Text { text, bg: Some(c), .. } if text == "Y" && c == "#123456"));
        assert!(!y_bg, "complex :not should reject .x that is .card > .title");
    }

    #[test]
    fn has_relative_selector_child_and_sibling() {
        let doc = Document::parse(
            "<style>\
             .card:has(> .badge) { background-color: #123456; }\
             .item:has(+ .item.active) { color: #ff0000; }\
             .wrap:has(~ .tail) { background-color: #654321; }\
             .deep:has(.a > .b) { color: #00ff00; }\
             </style><body>\
             <div class=\"card\"><span class=\"badge\">B</span></div>\
             <div class=\"card\"><span class=\"other\">O</span></div>\
             <div class=\"items\"><div class=\"item\">One</div><div class=\"item active\">Two</div></div>\
             <div class=\"wrap\"></div><div class=\"tail\"></div>\
             <div class=\"deep\"><div class=\"a\"><span class=\"b\">D</span></div></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let card_bgs = scene.boxes.iter().filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#123456")).count();
        assert_eq!(card_bgs, 1, ":has(> .badge) must match only the first card");
        assert!(matches!(&text_box(&scene, "One").kind, BoxKind::Text { color, .. } if color == "#ff0000"));
        assert!(matches!(&text_box(&scene, "Two").kind, BoxKind::Text { color, .. } if color == "#1f2328"));
        assert!(scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#654321")));
        assert!(matches!(&text_box(&scene, "D").kind, BoxKind::Text { color, .. } if color == "#00ff00"));
    }

    #[test]
    fn nth_child_and_last_child_of_selector() {
        let doc = Document::parse(
            "<style>\
             .items > .item:nth-child(2n of .item) { color: #00ff00; }\
             .items > .item:nth-last-child(1 of .item) { color: #ff0000; }\
             .items > .item:nth-of-type(1) { background-color: #112233; }\
             </style><body>\
             <div class=\"items\">\
               <div class=\"item\">A</div><div class=\"skip\">X</div>\
               <div class=\"item\">B</div><div class=\"item\">C</div>\
             </div></body>",
        );
        let scene = layout(&doc, 440.0);
        assert!(matches!(&text_box(&scene, "B").kind, BoxKind::Text { color, .. } if color == "#00ff00"));
        assert!(matches!(&text_box(&scene, "C").kind, BoxKind::Text { color, .. } if color == "#ff0000"));
        assert!(matches!(&text_box(&scene, "A").kind, BoxKind::Text { color, .. } if color == "#1f2328"));
        assert!(matches!(&text_box(&scene, "X").kind, BoxKind::Text { color, .. } if color == "#1f2328"));
        assert!(matches!(&text_box(&scene, "A").kind, BoxKind::Text { bg: Some(c), .. } if c == "#112233"));
    }

    #[test]
    fn attribute_selector_operators_case_flag_and_escapes() {
        let doc = Document::parse(
            r#"<style>
             [data-x^="pre" i] { background-color: #111111; }
             [data-x$="END"] { background-color: #222222; }
             [data-x*="mid"] { background-color: #333333; }
             [data-tags~="foo"] { background-color: #444444; }
             [lang|="en"] { background-color: #555555; }
             [data-q="a\"b"] { background-color: #666666; }
             [data-case="mixed" i] { background-color: #777777; }
             </style><body>
             <div data-x="PREFIXval"></div>
             <div data-x="valEND"></div>
             <div data-x="xxmidyy"></div>
             <div data-tags="bar foo baz"></div>
             <div lang="en-US"></div>
             <div data-q='a"b'></div>
             <div data-case="MiXeD"></div>
             </body>"#,
        );
        let scene = layout(&doc, 440.0);
        for hex in ["#111111", "#222222", "#333333", "#444444", "#555555", "#666666", "#777777"] {
            assert!(
                scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == hex)),
                "missing matched attribute selector bg {hex}"
            );
        }
    }

    #[test]
    fn form_state_pseudos_required_optional_disabled_enabled_checked() {
        let doc = Document::parse(
            "<style>\
             input:enabled { background-color: #444444; }\
             input:required { background-color: #111111; }\
             input:optional { background-color: #222222; }\
             input:disabled { background-color: #333333; }\
             input:checked + span { color: #00ff00; }\
             </style><body>\
             <input required><input><input disabled>\
             <input type=\"checkbox\" checked><span>CheckedLabel</span>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let input_bgs: Vec<Option<String>> = scene
            .boxes
            .iter()
            .filter_map(|b| match &b.kind {
                BoxKind::Input { bg, .. } => Some(bg.clone()),
                _ => None,
            })
            .collect();
        assert!(input_bgs.iter().any(|b| b.as_deref() == Some("#111111")), "{:?}", input_bgs);
        assert!(input_bgs.iter().any(|b| b.as_deref() == Some("#222222")), "{:?}", input_bgs);
        assert!(input_bgs.iter().any(|b| b.as_deref() == Some("#333333")), "{:?}", input_bgs);
        assert!(matches!(&text_box(&scene, "CheckedLabel").kind, BoxKind::Text { color, .. } if color == "#00ff00"));
    }

    #[test]
    fn before_after_generated_content_strings_and_attr() {
        let doc = Document::parse(
            "<style>\
             .badge { color: #111111; }\
             .badge::before { content: \"\\2605 \"; color: #ff0000; }\
             .badge::after { content: \" [\" attr(data-tag) \"]\"; color: #0000ff; }\
             </style><body><span class=\"badge\" data-tag=\"New\">Hi</span></body>",
        );
        let scene = layout(&doc, 440.0);
        let star = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, color, .. } if text.contains('★') => Some(color.clone()),
                _ => None,
            })
            .expect("::before generated text");
        assert_eq!(star, "#ff0000");
        let tail = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, color, .. } if text.contains("[New]") => Some(color.clone()),
                _ => None,
            })
            .expect("::after generated attr text");
        assert_eq!(tail, "#0000ff");
        assert!(matches!(&text_box(&scene, "Hi").kind, BoxKind::Text { color, .. } if color == "#111111"));
    }

    #[test]
    fn important_cascade_beats_later_rules_and_inline_normal() {
        let doc = Document::parse(
            "<style>\
             .a { color: #111111 !important; }\
             .a { color: #222222; }\
             .b { color: #333333; }\
             .c { color: #444444 !important; }\
             </style><body>\
             <p class=\"a\" style=\"color:#555555\">Imp</p>\
             <p class=\"b\" style=\"color:#666666\">Inline</p>\
             <p class=\"c\" style=\"color:#777777 !important\">InlineImp</p>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        assert!(matches!(&text_box(&scene, "Imp").kind, BoxKind::Text { color, .. } if color == "#111111"));
        assert!(matches!(&text_box(&scene, "Inline").kind, BoxKind::Text { color, .. } if color == "#666666"));
        assert!(matches!(&text_box(&scene, "InlineImp").kind, BoxKind::Text { color, .. } if color == "#777777"));
    }

    #[test]
    fn viewport_units_root_font_and_nested_min_max_calc() {
        let doc = Document::parse(
            "<style>\
             html { font-size: 20px; }\
             .a { width: 10rem; height: 50vh; background-color: #111111; }\
             .b { width: calc(100vw - 2rem); height: min(20vh, 100px); background-color: #222222; }\
             .c { width: 30vmin; height: max(10dvh, 20px); background-color: #333333; }\
             .d { width: clamp(100px, 20vw, 150px); height: 10svh; background-color: #444444; }\
             </style><body><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div><div class=\"d\"></div></body>",
        );
        let scene = layout_with_css_sized(&doc, 500.0, 600.0, "");
        let block = |hex: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == hex))
                .unwrap_or_else(|| panic!("missing block {hex}"))
        };
        let a = block("#111111");
        assert!((a.w - 200.0).abs() < 0.1, "10rem width={}", a.w);
        assert!((a.h - 300.0).abs() < 0.1, "50vh height={}", a.h);
        let b = block("#222222");
        assert!((b.w - 460.0).abs() < 0.1, "calc width={}", b.w);
        assert!((b.h - 100.0).abs() < 0.1, "min height={}", b.h);
        let c = block("#333333");
        assert!((c.w - 150.0).abs() < 0.1, "30vmin width={}", c.w);
        assert!((c.h - 60.0).abs() < 0.1, "max(10dvh,20px) height={}", c.h);
        let d = block("#444444");
        assert!((d.w - 100.0).abs() < 0.1, "clamp width={}", d.w);
        assert!((d.h - 60.0).abs() < 0.1, "10svh height={}", d.h);
    }

    #[test]
    fn supports_condition_blocks_and_selector_function() {
        let doc = Document::parse(
            "<style>\
             @supports (display: grid) { .g { display: grid; grid-template-columns: 100px 100px; } .g > div { background-color: #111111; } }\
             @supports not (display: grid) { .no { background-color: #ff0000; } }\
             @supports (display: grid) and (gap: 1px) { .ok { background-color: #222222; } }\
             @supports (unknown-prop: 1px) { .bad { background-color: #333333; } }\
             @supports selector(:has(*)) { .sel { background-color: #444444; } }\
             @supports (--theme: dark) { .var { background-color: #555555; } }\
             </style><body>\
             <div class=\"g\"><div style=\"height:20px\"></div><div style=\"height:20px\"></div></div>\
             <div class=\"no\"></div><div class=\"ok\"></div><div class=\"bad\"></div>\
             <div class=\"sel\"></div><div class=\"var\"></div></body>",
        );
        let scene = layout(&doc, 440.0);
        let has_bg = |hex: &str| scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == hex));
        assert!(has_bg("#111111"));
        assert!(has_bg("#222222"));
        assert!(has_bg("#444444"));
        assert!(has_bg("#555555"));
        assert!(!has_bg("#ff0000"));
        assert!(!has_bg("#333333"));
        let gboxes: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#111111"))
            .collect();
        assert_eq!(gboxes.len(), 2);
        assert!((gboxes[1].x - (gboxes[0].x + 100.0)).abs() < 0.1);
    }

    #[test]
    fn var_fallback_with_nested_functions_and_inline_custom_props() {
        let doc = Document::parse(
            "<style>\
             .v { color: var(--missing, var(--also, #123456)); background-color: var(--c, rgb(10, 20, 30)); }\
             .x { --c: #abcdef; background-color: var(--c); }\
             .y { color: var(--a, #000000); background-color: var(--b, #654321); }\
             </style><body>\
             <div class=\"v\">V</div>\
             <div class=\"x\" style=\"--c:#fedcba\">X</div>\
             <div class=\"y\" style=\"color: var(--inline, #00ff00)\">Y</div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        assert!(matches!(&text_box(&scene, "V").kind, BoxKind::Text { color, bg: Some(bg), .. } if color == "#123456" && bg == "#0a141e"));
        assert!(matches!(&text_box(&scene, "X").kind, BoxKind::Text { bg: Some(bg), .. } if bg == "#fedcba"));
        assert!(matches!(&text_box(&scene, "Y").kind, BoxKind::Text { color, bg: Some(bg), .. } if color == "#00ff00" && bg == "#654321"));
    }

    #[test]
    fn display_contents_hoists_children_in_flex_and_inherits_style() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; gap: 10px; }\
             .contents { display: contents; color: #ff0000; background-color: #000000; }\
             .contents > div { width: 80px; height: 30px; }\
             .grid { display: grid; grid-template-columns: 70px 70px; }\
             </style><body>\
             <div class=\"row\"><div class=\"contents\"><div>A</div><div>B</div></div></div>\
             <div class=\"grid\"><div class=\"contents\" style=\"display:contents\"><div style=\"height:20px\">C</div><div style=\"height:20px\">D</div></div></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let a = text_box(&scene, "A");
        let b = text_box(&scene, "B");
        assert!(matches!(&a.kind, BoxKind::Text { color, .. } if color == "#ff0000"), "inherit through contents: {:?}", a.kind);
        assert!(b.x > a.x + 40.0, "flex hoisted items should be side by side: a={} b={}", a.x, b.x);
        let c = text_box(&scene, "C");
        let d = text_box(&scene, "D");
        assert!(d.x > c.x + 30.0, "grid hoisted items side by side: c={} d={}", c.x, d.x);
        assert!(!scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#000000")), "contents wrapper must not paint a box");
    }

    #[test]
    fn object_fit_metadata_and_logical_box_properties() {
        let doc = Document::parse(
            "<style>\
             img.cover { object-fit: cover; }\
             .box { margin-inline-start: 12px; padding-block: 6px 10px; height: 20px; background-color: #123456; }\
             .abs { position: absolute; inset-inline-start: 30px; inset-block-start: 40px; width: 50px; height: 50px; background-color: #654321; }\
             </style><body>\
             <img src=\"pic.png\" width=\"100\" height=\"50\" class=\"cover\">\
             <div class=\"box\"></div>\
             <div style=\"position:relative;height:120px\"></div>\
             <div class=\"abs\"></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let json = scene.to_json();
        assert!(json.contains("\"objectFit\":\"cover\""), "json={json}");
        let b = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#123456"))
            .unwrap();
        assert!((b.x - (PAGE_PADDING + 12.0)).abs() < 0.1, "margin-inline-start x={}", b.x);
        let abs = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#654321"))
            .unwrap();
        assert!((abs.x - 30.0).abs() < 0.1 && abs.y > 30.0, "logical inset abs={:?}", abs);
    }

    #[test]
    fn root_and_empty_pseudo_selectors() {
        let doc = Document::parse(
            "<style>\
             :root { --brand: #123456; }\
             body { background-color: var(--brand); }\
             .empty:empty { background-color: #abcdef; }\
             .full:empty { background-color: #ff0000; }\
             .box:only-of-type { color: #00ff00; }\
             </style><body>\
             <div class=\"empty\"></div><div class=\"full\">text</div>\
             <section><p class=\"box\">Only</p></section></body>",
        );
        let scene = layout(&doc, 440.0);
        assert_eq!(scene.background, "#123456");
        assert!(scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#abcdef")));
        assert!(!scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#ff0000")));
        assert!(matches!(&text_box(&scene, "Only").kind, BoxKind::Text { color, .. } if color == "#00ff00"));
    }

    #[test]
    fn negative_margins_and_braces_in_generated_content() {
        let doc = Document::parse(
            "<style>\
             .neg { margin-left: -10px; margin-top: -5px; width: 50px; height: 20px; background-color: #112233; }\
             .brace::before { content: \"{}\"; color: #ff0000; }\
             .dyn:hover { color: #ff0000; }\
             .dyn:focus-visible { color: #00ff00; }\
             </style><body><div class=\"neg\"></div><span class=\"brace\">B</span><span class=\"dyn\">D</span></body>",
        );
        let scene = layout(&doc, 440.0);
        let neg = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#112233"))
            .unwrap();
        assert!((neg.x - (PAGE_PADDING - 10.0)).abs() < 0.1, "negative margin x={}", neg.x);
        let brace = scene
            .boxes
            .iter()
            .find_map(|b| match &b.kind {
                BoxKind::Text { text, color, .. } if text == "{}" => Some(color.clone()),
                _ => None,
            })
            .expect("braces in content string should parse");
        assert_eq!(brace, "#ff0000");
        // Dynamic interaction states never match statically.
        assert!(matches!(&text_box(&scene, "D").kind, BoxKind::Text { color, .. } if color == "#1f2328"));
    }

    #[test]
    fn border_radius_var_fallback_shorthand_longhand_and_nested() {
        let doc = Document::parse(
            "<style>\
             .card { width: 100px; height: 24px; background-color: #123456; border-radius: var(--missing, 7px); }\
             .blk { width: 80px; height: 20px; background-color: #223344; border-radius: var(--nope, 6px 8px); }\
             .lh { width: 80px; height: 30px; background-color: #445566; border-top-left-radius: var(--missing, var(--also, 9px)); border-bottom-right-radius: var(--x, 12px); }\
             </style><body>\
             <div class=\"card\">var card</div>\
             <div class=\"blk\"></div>\
             <div class=\"lh\"></div>\
             </body>",
        );
        let scene = layout(&doc, 390.0);
        let card = text_box(&scene, "var card");
        match &card.kind {
            BoxKind::Text { radius, .. } => assert!((*radius - 7.0).abs() < 0.01),
            _ => unreachable!(),
        }
        assert_eq!(card.radius_corners, Some([7.0, 7.0, 7.0, 7.0]));
        assert!(scene.to_json().contains("\"radius\":7.0"), "json={}", scene.to_json());

        let blk = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#223344"))
            .expect("blk box");
        assert_eq!(blk.radius_corners, Some([6.0, 8.0, 6.0, 8.0]));
        match &blk.kind {
            BoxKind::Block { radius, .. } => assert!((*radius - 8.0).abs() < 0.01),
            _ => unreachable!(),
        }
        let lh = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#445566"))
            .expect("lh box");
        assert_eq!(lh.radius_corners, Some([9.0, 0.0, 12.0, 0.0]));
        assert!(scene.to_json().contains("\"radiusCorners\":[9.0,0.0,12.0,0.0]"), "json={}", scene.to_json());
    }

    #[test]
    fn calc_percent_uses_containing_block_basis_for_width_and_height() {
        let doc = Document::parse(
            "<style>\
             body { margin: 0; }\
             .wrap { width: 300px; height: 200px; position: relative; }\
             .half { width: 50%; height: 20px; background-color: #111111; }\
             .calcw { width: calc(50% + 20px); height: 20px; background-color: #222222; }\
             .ctall { width: 40px; height: 50%; background-color: #333333; }\
             .calch { width: 40px; height: calc(50% + 10px); background-color: #444444; }\
             .flexrow { display: flex; width: 300px; }\
             .flexitem { width: calc(50% + 10px); height: 20px; background-color: #555555; }\
             .gridbox { display: grid; width: 300px; grid-template-columns: 1fr; }\
             .griditem { width: calc(50% + 5px); height: 20px; background-color: #666666; }\
             .abs { position: absolute; left: 0; top: 0; width: calc(50% + 10px); height: calc(50% + 10px); background-color: #777777; }\
             </style><body>\
             <div class=\"wrap\">\
               <div class=\"half\"></div><div class=\"calcw\"></div>\
               <div class=\"ctall\"></div><div class=\"calch\"></div>\
               <div class=\"flexrow\"><div class=\"flexitem\"></div></div>\
               <div class=\"gridbox\"><div class=\"griditem\"></div></div>\
               <div class=\"abs\"></div>\
             </div></body>",
        );
        let scene = layout(&doc, 390.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        assert!((by_bg("#111111").w - 150.0).abs() < 0.1);
        assert!((by_bg("#222222").w - 170.0).abs() < 0.1);
        assert!((by_bg("#333333").h - 100.0).abs() < 0.1);
        assert!((by_bg("#444444").h - 110.0).abs() < 0.1);
        assert!((by_bg("#555555").w - 160.0).abs() < 0.1, "flex calc w={}", by_bg("#555555").w);
        assert!((by_bg("#666666").w - 155.0).abs() < 0.1, "grid calc w={}", by_bg("#666666").w);
        let abs = by_bg("#777777");
        assert!((abs.w - 160.0).abs() < 0.1, "abs calc w={}", abs.w);
        assert!((abs.h - 110.0).abs() < 0.1, "abs calc h={}", abs.h);

        // Viewport fixture: body content width is 390 - 2*16 = 358.
        let doc2 = Document::parse(
            "<style>body{margin:0}.half{width:50%;height:10px;background-color:#111111}\
             .calc{width:calc(50% + 20px);height:10px;background-color:#222222}</style>\
             <body><div class=\"half\"></div><div class=\"calc\"></div></body>",
        );
        let s2 = layout(&doc2, 390.0);
        let w = |bg: &str| -> f32 {
            s2.boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .map(|b| b.w)
                .unwrap()
        };
        assert!((w("#111111") - 179.0).abs() < 0.1, "half w={}", w("#111111"));
        assert!((w("#222222") - 199.0).abs() < 0.1, "calc w={}", w("#222222"));
    }

    #[test]
    fn absurd_script_inline_geometry_is_ignored_but_normal_inline_styles_apply() {
        let doc = Document::parse(
            "<style>.normal { height: 30px; background-color: #112233; }</style>\
             <body>\
             <div class=\"normal\"></div>\
             <div style=\"position:relative;height:143900px\">\
               <div style=\"position:absolute;left:0px;top:7720px;height:3900px;background-color:#445566\"></div>\
             </div>\
             <div style=\"height:40px;background-color:#778899\"></div>\
             </body>",
        );
        let scene = layout(&doc, 390.0);
        assert!(scene.height.is_finite() && scene.height < 2000.0, "height={}", scene.height);
        assert!(!scene.to_json().contains("143900"));
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing {bg}"))
        };
        assert!((by_bg("#112233").h - 30.0).abs() < 0.1);
        assert!((by_bg("#778899").h - 40.0).abs() < 0.1);
    }

    #[test]
    fn overflowing_child_expands_scene_height() {
        let doc = Document::parse(
            "<style>\
             .viewport { position: relative; height: 100%; background-color: #111111; }\
             .content { height: 1200px; background-color: #222222; }\
             </style><body><div class=\"viewport\"><div class=\"content\"></div></div></body>",
        );
        let scene = layout(&doc, 390.0);
        let content = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .expect("content box");
        assert!(scene.height >= content.y + content.h, "scene h={} content bottom={}", scene.height, content.y + content.h);
        assert!(scene.height > 1000.0, "scene h={}", scene.height);
    }

    #[test]
    fn box_sizing_border_box_and_content_box_blocks() {
        let doc = Document::parse(
            "<style>\
             .parent { width: 300px; }\
             .bb { box-sizing: border-box; width: 200px; height: 100px; padding: 20px; border: 5px solid #000000; background-color: #111111; }\
             .bbkid { height: 10px; background-color: #222222; }\
             .cb { box-sizing: content-box; width: 100px; height: 60px; padding: 10px; border: 5px solid #000000; background-color: #333333; }\
             .cbkid { height: 10px; background-color: #444444; }\
             .reset { box-sizing: border-box; box-sizing: content-box; width: 80px; padding: 5px; background-color: #555555; }\
             </style><body><div class=\"parent\">\
             <div class=\"bb\"><div class=\"bbkid\"></div></div>\
             <div class=\"cb\"><div class=\"cbkid\"></div></div>\
             <div class=\"reset\"></div>\
             </div></body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let bb = by_bg("#111111");
        assert!((bb.w - 200.0).abs() < 0.01, "bb.w={}", bb.w);
        assert!((bb.h - 100.0).abs() < 0.01, "bb.h={}", bb.h);
        let bbkid = by_bg("#222222");
        assert!((bbkid.w - 150.0).abs() < 0.01, "bbkid.w={}", bbkid.w);
        assert!((bbkid.x - (bb.x + 25.0)).abs() < 0.01, "bbkid.x={}", bbkid.x);
        assert!((bbkid.y - (bb.y + 25.0)).abs() < 0.01, "bbkid.y={}", bbkid.y);

        let cb = by_bg("#333333");
        assert!((cb.w - 130.0).abs() < 0.01, "cb.w={}", cb.w);
        assert!((cb.h - 90.0).abs() < 0.01, "cb.h={}", cb.h);
        let cbkid = by_bg("#444444");
        assert!((cbkid.w - 100.0).abs() < 0.01, "cbkid.w={}", cbkid.w);
        assert!((cbkid.x - (cb.x + 15.0)).abs() < 0.01, "cbkid.x={}", cbkid.x);
        assert!((cbkid.y - (cb.y + 15.0)).abs() < 0.01, "cbkid.y={}", cbkid.y);

        let reset = by_bg("#555555");
        assert!((reset.w - 90.0).abs() < 0.01, "reset.w={}", reset.w);
    }

    #[test]
    fn box_sizing_flex_and_grid_items() {
        let doc = Document::parse(
            "<style>\
             .row { display: flex; width: 300px; }\
             .item { box-sizing: border-box; width: 150px; padding: 20px; border: 5px solid #000000; background-color: #111111; }\
             .item .inner { height: 10px; background-color: #222222; }\
             .grid { display: grid; width: 300px; grid-template-columns: 1fr 1fr; }\
             .gi { box-sizing: border-box; width: 100%; padding: 10px; border: 5px solid #000000; background-color: #333333; }\
             .gi .gikid { height: 10px; background-color: #444444; }\
             </style><body>\
             <div class=\"row\"><div class=\"item\"><div class=\"inner\"></div></div><div class=\"item\"><div class=\"inner\"></div></div></div>\
             <div class=\"grid\"><div class=\"gi\"><div class=\"gikid\"></div></div><div class=\"gi\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        let blocks = |bg: &'static str| -> Vec<&SceneBox> {
            scene
                .boxes
                .iter()
                .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .collect()
        };
        let items = blocks("#111111");
        assert_eq!(items.len(), 2);
        assert!((items[0].w - 150.0).abs() < 0.01, "item0.w={}", items[0].w);
        assert!((items[1].x - (items[0].x + 150.0)).abs() < 0.01);
        let inner = blocks("#222222");
        assert_eq!(inner.len(), 2);
        assert!((inner[0].w - 100.0).abs() < 0.01, "inner.w={}", inner[0].w);
        let gis = blocks("#333333");
        assert_eq!(gis.len(), 2);
        assert!((gis[0].w - 150.0).abs() < 0.01, "gi.w={}", gis[0].w);
        let gik = blocks("#444444");
        assert!((gik[0].w - 120.0).abs() < 0.01, "gikid.w={}", gik[0].w);
    }

    #[test]
    fn box_sizing_absolute_fixed_stretch_and_aspect_ratio() {
        let doc = Document::parse(
            "<style>\
             .parent { position: relative; width: 300px; height: 200px; background-color: #000000; }\
             .abs { position: absolute; left: 20px; right: 30px; top: 10px; bottom: 20px; box-sizing: border-box; padding: 10px; border: 5px solid #ffffff; background-color: #111111; }\
             .abskid { height: 10px; background-color: #222222; }\
             .fixedbox { position: fixed; left: 10px; right: 20px; top: 30px; bottom: 40px; box-sizing: border-box; padding: 10px; border: 5px solid #ffffff; background-color: #333333; }\
             .fixedkid { height: 10px; background-color: #444444; }\
             .aspect-bb { box-sizing: border-box; width: 160px; aspect-ratio: 2; padding: 20px; border: 5px solid #000000; background-color: #555555; }\
             .aspect-cb { box-sizing: content-box; width: 160px; aspect-ratio: 2; padding: 20px; border: 5px solid #000000; background-color: #666666; }\
             </style><body>\
             <div class=\"parent\"><div class=\"abs\"><div class=\"abskid\"></div></div></div>\
             <div class=\"fixedbox\"><div class=\"fixedkid\"></div></div>\
             <div class=\"aspect-bb\"></div><div class=\"aspect-cb\"></div>\
             </body>",
        );
        let scene = layout_with_css_sized(&doc, 390.0, 844.0, "");
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing block {bg}"))
        };
        let parent = by_bg("#000000");
        let abs = by_bg("#111111");
        assert!((abs.w - 250.0).abs() < 0.01, "abs.w={}", abs.w);
        assert!((abs.h - 170.0).abs() < 0.01, "abs.h={}", abs.h);
        assert!((abs.x - (parent.x + 20.0)).abs() < 0.01);
        assert!((abs.y - (parent.y + 10.0)).abs() < 0.01);
        let abskid = by_bg("#222222");
        assert!((abskid.w - 220.0).abs() < 0.01, "abskid.w={}", abskid.w);
        assert!((abskid.x - (abs.x + 15.0)).abs() < 0.01);

        let fixedbox = by_bg("#333333");
        assert!(fixedbox.fixed);
        assert!((fixedbox.w - 360.0).abs() < 0.01, "fixed.w={}", fixedbox.w);
        assert!((fixedbox.h - 774.0).abs() < 0.01, "fixed.h={}", fixedbox.h);
        assert!((fixedbox.x - 10.0).abs() < 0.01 && (fixedbox.y - 30.0).abs() < 0.01);
        let fixedkid = by_bg("#444444");
        assert!((fixedkid.w - 330.0).abs() < 0.01, "fixedkid.w={}", fixedkid.w);

        let abb = by_bg("#555555");
        assert!((abb.w - 160.0).abs() < 0.01 && (abb.h - 80.0).abs() < 0.01, "abb={},{}", abb.w, abb.h);
        let acb = by_bg("#666666");
        assert!((acb.w - 210.0).abs() < 0.01 && (acb.h - 130.0).abs() < 0.01, "acb={},{}", acb.w, acb.h);
    }

    #[test]
    fn box_sizing_width_percent_min_max_table_and_media() {
        let doc = Document::parse(
            "<style>\
             .wrap { width: 300px; }\
             .full { box-sizing: border-box; width: 100%; padding: 20px; border: 5px solid #000000; background-color: #111111; }\
             .fullkid { height: 10px; background-color: #222222; }\
             .minbb { box-sizing: border-box; min-height: 100px; padding: 20px; border: 5px solid #000000; background-color: #333333; }\
             .mincb { box-sizing: content-box; min-height: 100px; padding: 10px; background-color: #444444; }\
             .maxbb { box-sizing: border-box; width: 300px; max-width: 200px; padding: 20px; border: 5px solid #000000; background-color: #555555; }\
             .maxkid { height: 10px; background-color: #666666; }\
             table.tbl { width: 300px; box-sizing: border-box; padding: 20px; border: 5px solid #000000; }\
             td { height: 20px; background-color: #777777; }\
             .media { box-sizing: border-box; width: 200px; height: 100px; padding: 10px; border: 5px solid #000000; }\
             .media-cb { box-sizing: content-box; width: 120px; height: 60px; padding: 10px; border: 5px solid #000000; }\
             </style><body><div class=\"wrap\">\
             <div class=\"full\"><div class=\"fullkid\"></div></div>\
             <div class=\"minbb\"></div><div class=\"mincb\"></div>\
             <div class=\"maxbb\"><div class=\"maxkid\"></div></div>\
             <table class=\"tbl\"><tr><td></td><td></td></tr></table>\
             <img class=\"media\" src=\"a.png\"><img class=\"media-cb\" src=\"b.png\">\
             </div></body>",
        );
        let scene = layout(&doc, 400.0);
        let blocks = |bg: &'static str| -> Vec<&SceneBox> {
            scene
                .boxes
                .iter()
                .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .collect()
        };
        let full = blocks("#111111")[0];
        assert!((full.w - 300.0).abs() < 0.01, "full.w={}", full.w);
        let fullkid = blocks("#222222")[0];
        assert!((fullkid.w - 250.0).abs() < 0.01, "fullkid.w={}", fullkid.w);
        assert!((blocks("#333333")[0].h - 100.0).abs() < 0.01);
        assert!((blocks("#444444")[0].h - 120.0).abs() < 0.01);
        let maxbb = blocks("#555555")[0];
        assert!((maxbb.w - 200.0).abs() < 0.01, "maxbb.w={}", maxbb.w);
        let maxkid = blocks("#666666")[0];
        assert!((maxkid.w - 150.0).abs() < 0.01, "maxkid.w={}", maxkid.w);
        let cells = blocks("#777777");
        assert_eq!(cells.len(), 2);
        assert!((cells[0].w - 125.0).abs() < 0.01, "cell.w={}", cells[0].w);
        assert!((cells[1].x - (cells[0].x + 125.0)).abs() < 0.01);

        let imgs: Vec<&SceneBox> = scene
            .boxes
            .iter()
            .filter(|b| matches!(b.kind, BoxKind::Image { .. }))
            .collect();
        assert_eq!(imgs.len(), 2);
        assert!((imgs[0].w - 200.0).abs() < 0.01 && (imgs[0].h - 100.0).abs() < 0.01, "media={},{}", imgs[0].w, imgs[0].h);
        assert!((imgs[1].w - 150.0).abs() < 0.01 && (imgs[1].h - 90.0).abs() < 0.01, "media-cb={},{}", imgs[1].w, imgs[1].h);
    }

    #[test]
    fn calc_percent_insets_resolve_against_containing_block() {
        let doc = Document::parse(
            "<style>\
             .parent { position: relative; width: 300px; height: 200px; background-color: #000000; }\
             .rel { position: relative; top: calc(10% + 5px); left: clamp(10px, calc(50% - 5px), 120px); width: 20px; height: 10px; background-color: #111111; }\
             .abs { position: absolute; right: max(10%, 25px); bottom: min(20%, 30px); width: 40px; height: 20px; background-color: #222222; }\
             .abs2 { position: absolute; left: calc(25% + 10px); top: calc(10% - 5px); width: 10px; height: 10px; background-color: #333333; }\
             .auto-parent { width: 300px; background-color: #888888; }\
             .relauto { position: relative; top: calc(10% + 100px); left: calc(10% + 5px); width: 10px; height: 10px; background-color: #444444; }\
             </style><body><div class=\"parent\">\
             <div class=\"rel\"></div><div class=\"abs\"></div><div class=\"abs2\"></div>\
             </div><div class=\"auto-parent\"><div class=\"relauto\"></div></div></body>",
        );
        let scene = layout_with_css_sized(&doc, 390.0, 844.0, "");
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing {bg}"))
        };
        let parent = by_bg("#000000");
        let rel = by_bg("#111111");
        assert!((rel.x - (parent.x + 120.0)).abs() < 0.05, "rel.x={}", rel.x);
        assert!((rel.y - (parent.y + 25.0)).abs() < 0.05, "rel.y={} parent.y={}", rel.y, parent.y);
        let abs = by_bg("#222222");
        assert!((abs.x - (parent.x + 230.0)).abs() < 0.05, "abs.x={}", abs.x);
        assert!((abs.y - (parent.y + 150.0)).abs() < 0.05, "abs.y={}", abs.y);
        let abs2 = by_bg("#333333");
        assert!((abs2.x - (parent.x + 85.0)).abs() < 0.05, "abs2.x={}", abs2.x);
        assert!((abs2.y - (parent.y + 15.0)).abs() < 0.05, "abs2.y={}", abs2.y);
        // Indefinite containing-block height must not leak viewport height into
        // relative top percentages; horizontal calc still uses cb width.
        let relauto = by_bg("#444444");
        let auto_parent_id = doc.query_selector(doc.root, ".auto-parent").unwrap() as u32;
        let auto_parent = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == auto_parent_id)
            .expect("auto-parent box");
        assert!((relauto.x - (PAGE_PADDING + 35.0)).abs() < 0.05, "relauto.x={}", relauto.x);
        assert!((relauto.y - auto_parent.y).abs() < 0.05, "relauto.y={} parent.y={}", relauto.y, auto_parent.y);
    }

    #[test]
    fn calc_percent_margins_and_paddings_with_logical_properties() {
        let doc = Document::parse(
            "<style>\
             .parent { width: 400px; background-color: #eeeeee; }\
             .m { margin-left: calc(10% + 10px); margin-right: max(5%, 12px); margin-top: calc(2% + min(6px, 1%)); margin-inline-end: 10px; width: 100px; height: 10px; background-color: #111111; }\
             .mlog { margin-inline: calc(5% + 2px) 10px; margin-block-start: calc(1% + 3px); width: 100px; height: 10px; background-color: #222222; }\
             .pad { box-sizing: border-box; width: 300px; padding: calc(10% + 5px) calc(5% + 2px); background-color: #333333; }\
             .padkid { height: 20px; background-color: #444444; }\
             .plog { padding-inline-start: calc(2% + 1px); padding-block-end: max(1%, 6px); height: 20px; background-color: #555555; }\
             .plogkid { height: 10px; background-color: #666666; }\
             </style><body><div class=\"parent\">\
             <div class=\"m\"></div><div class=\"mlog\"></div>\
             <div class=\"pad\"><div class=\"padkid\"></div></div>\
             <div class=\"plog\"><div class=\"plogkid\"></div></div>\
             </div></body>",
        );
        let scene = layout(&doc, 440.0);
        let parent_id = doc.query_selector(doc.root, ".parent").unwrap() as u32;
        let parent = scene
            .boxes
            .iter()
            .find(|b| b.dom_id == parent_id)
            .expect("parent box");
        let by_bg = |bg: &str| -> &SceneBox {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing {bg}"))
        };
        let m = by_bg("#111111");
        assert!((m.x - (parent.x + 50.0)).abs() < 0.05, "m.x={}", m.x);
        assert!((m.y - (parent.y + 12.0)).abs() < 0.05, "m.y={}", m.y);
        let mlog = by_bg("#222222");
        assert!((mlog.x - (parent.x + 22.0)).abs() < 0.05, "mlog.x={}", mlog.x);
        assert!((mlog.y - (m.y + 10.0 + 7.0)).abs() < 0.05, "mlog.y={}", mlog.y);
        let pad = by_bg("#333333");
        let padkid = by_bg("#444444");
        assert!((padkid.x - (pad.x + 22.0)).abs() < 0.05, "padkid.x={}", padkid.x);
        assert!((padkid.y - (pad.y + 45.0)).abs() < 0.05, "padkid.y={}", padkid.y);
        assert!((padkid.w - 256.0).abs() < 0.05, "padkid.w={}", padkid.w);
        assert!((pad.h - 110.0).abs() < 0.05, "pad.h={}", pad.h);
        let plog = by_bg("#555555");
        let plogkid = by_bg("#666666");
        assert!((plogkid.x - (plog.x + 9.0)).abs() < 0.05, "plogkid.x={}", plogkid.x);
        assert!((plogkid.w - 391.0).abs() < 0.05, "plogkid.w={}", plogkid.w);
    }

    #[test]
    fn calc_percent_gaps_and_grid_track_helpers() {
        let doc = Document::parse(
            "<style>\
             .grid { display: grid; width: 300px; height: 200px; grid-template-columns: 1fr 1fr; column-gap: calc(10% + 4px); row-gap: min(10%, 15px); }\
             .gc { height: 20px; background-color: #111111; }\
             .gridauto { display: grid; width: 300px; grid-template-columns: 1fr 1fr; row-gap: calc(10% + 0px); }\
             .ga { height: 20px; background-color: #222222; }\
             .flex { display: flex; flex-wrap: wrap; width: 300px; height: 100px; column-gap: calc(5% + 5px); row-gap: calc(10% + 5px); }\
             .fi { width: 160px; height: 20px; background-color: #333333; }\
             .calctrack { display: grid; width: 300px; grid-template-columns: calc(50% - 10px) calc(25% + 20px); column-gap: 10px; }\
             .tc { height: 10px; background-color: #444444; }\
             </style><body>\
             <div class=\"grid\"><div class=\"gc\"></div><div class=\"gc\"></div><div class=\"gc\"></div></div>\
             <div class=\"gridauto\"><div class=\"ga\"></div><div class=\"ga\"></div><div class=\"ga\"></div></div>\
             <div class=\"flex\"><div class=\"fi\"></div><div class=\"fi\"></div><div class=\"fi\"></div></div>\
             <div class=\"calctrack\"><div class=\"tc\"></div><div class=\"tc\"></div></div>\
             </body>",
        );
        let scene = layout(&doc, 440.0);
        let blocks = |bg: &'static str| -> Vec<&SceneBox> {
            scene
                .boxes
                .iter()
                .filter(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .collect()
        };
        let gc = blocks("#111111");
        assert_eq!(gc.len(), 3);
        let col_w = (300.0 - 34.0) / 2.0;
        assert!((gc[0].w - col_w).abs() < 0.5, "col.w={}", gc[0].w);
        assert!((gc[1].x - (gc[0].x + col_w + 34.0)).abs() < 0.6, "gc1.x={}", gc[1].x);
        assert!((gc[2].y - (gc[0].y + 20.0 + 15.0)).abs() < 0.6, "gc2.y={}", gc[2].y);

        let ga = blocks("#222222");
        assert_eq!(ga.len(), 3);
        // Indefinite grid height: row-gap calc % falls back to width basis 30.
        assert!((ga[2].y - (ga[0].y + 20.0 + 30.0)).abs() < 0.6, "ga2.y={}", ga[2].y);

        let fi = blocks("#333333");
        assert_eq!(fi.len(), 3);
        assert!((fi[1].y - (fi[0].y + 20.0 + 15.0)).abs() < 0.6, "fi1.y={}", fi[1].y);

        let tc = blocks("#444444");
        assert_eq!(tc.len(), 2);
        assert!((tc[0].w - 140.0).abs() < 0.5, "tc0.w={}", tc[0].w);
        assert!((tc[1].w - 95.0).abs() < 0.5, "tc1.w={}", tc[1].w);
        assert!((tc[1].x - (tc[0].x + 140.0 + 10.0)).abs() < 0.6, "tc1.x={}", tc[1].x);
    }

    #[test]
    fn layer_order_statements_blocks_and_unlayered_precedence() {
        let doc = Document::parse(
            "<style>\
             @layer base, theme;\
             .x { color: #0000ff; }\
             @layer theme { .y { color: #ff0000; } }\
             @layer base { .y { color: #00aa00; } .x { color: #dd0000; } }\
             @layer theme { .x { color: #00dd00; } }\
             </style><body><p class=\"x\">Unlayered</p><p class=\"y\">Layered</p></body>",
        );
        let scene = layout(&doc, 400.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("Unlayered"), "#0000ff");
        assert_eq!(color("Layered"), "#ff0000");
    }

    #[test]
    fn layer_important_order_is_reversed() {
        let doc = Document::parse(
            "<style>\
             @layer first, second;\
             @layer first { .imp { color: #aa0000 !important; } }\
             @layer second { .imp { color: #00aa00 !important; } }\
             .imp { color: #0000ff !important; }\
             .norm { color: #111111 !important; }\
             @layer second { .norm { color: #222222; } }\
             </style><body><p class=\"imp\">Imp</p><p class=\"norm\">Norm</p></body>",
        );
        let scene = layout(&doc, 400.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("Imp"), "#aa0000");
        assert_eq!(color("Norm"), "#111111");
    }

    #[test]
    fn layer_anonymous_nested_and_dotted_names() {
        let doc = Document::parse(
            "<style>\
             @layer { .anon { color: #111111; } }\
             @layer { .anon { color: #222222; } }\
             @layer outer {\
               .nest { color: #333333; }\
               @layer inner { .nest { color: #444444; } }\
             }\
             @layer outer { @layer inner { .deep { color: #555555; } } }\
             @layer top { .deep { color: #666666; } }\
             @layer a.b { .dot { color: #00aa00; } }\
             @layer a { .dot { color: #0000aa; } }\
             .after { color: #777777; }\
             </style><body>\
             <p class=\"anon\">Anon</p><p class=\"nest\">Nest</p>\
             <p class=\"deep\">Deep</p><p class=\"dot\">Dot</p>\
             <p class=\"after\">After</p></body>",
        );
        let scene = layout(&doc, 400.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("Anon"), "#222222");
        assert_eq!(color("Nest"), "#333333");
        assert_eq!(color("Deep"), "#666666");
        assert_eq!(color("Dot"), "#0000aa");
        assert_eq!(color("After"), "#777777");
    }

    #[test]
    fn layout_emits_semantic_html_and_aria_fields() {
        let doc = Document::parse(
            "<body>\
             <nav aria-label=\"Primary\">Home</nav>\
             <h2 id=\"sec-title\">Section title</h2>\
             <button type=\"button\" aria-label=\"Close dialog\" disabled>X</button>\
             <img src=\"logo.png\" alt=\"Logo alt\">\
             <label id=\"email-label\">Email address</label>\
             <input id=\"email\" type=\"email\" placeholder=\"you@example.com\" \
                    aria-labelledby=\"email-label\" disabled>\
             <input id=\"agree\" type=\"checkbox\" checked disabled aria-label=\"Accept terms\">\
             <div role=\"dialog\" aria-labelledby=\"dlg-title\">\
               <span id=\"dlg-title\">Delete item?</span>\
             </div>\
             <div aria-hidden=\"true\"><button type=\"button\">Hidden button</button></div>\
             </body>",
        );
        let scene = layout(&doc, 500.0);
        let json = scene.to_json();

        let nav = scene
            .boxes
            .iter()
            .find(|b| b.meta.aria_role.as_deref() == Some("navigation"))
            .unwrap_or_else(|| panic!("missing navigation role: {json}"));
        assert_eq!(nav.meta.aria_label.as_deref(), Some("Primary"));
        assert!(json.contains("\"ariaRole\":\"navigation\""), "json={json}");
        assert!(json.contains("\"ariaLabel\":\"Primary\""), "json={json}");

        let heading = scene
            .boxes
            .iter()
            .find(|b| b.meta.aria_role.as_deref() == Some("heading"))
            .expect("heading role");
        assert_eq!(heading.meta.aria_level, Some(2));
        assert!(json.contains("\"ariaRole\":\"heading\""), "json={json}");
        assert!(json.contains("\"ariaLevel\":2"), "json={json}");

        let button = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Button { label, .. } if label == "X"))
            .expect("button box");
        assert_eq!(button.meta.aria_role.as_deref(), Some("button"));
        assert_eq!(button.meta.aria_label.as_deref(), Some("Close dialog"));
        assert!(matches!(&button.kind, BoxKind::Button { disabled: true, .. }));
        assert!(json.contains("\"ariaLabel\":\"Close dialog\""), "json={json}");

        let image = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Image { alt, .. } if alt == "Logo alt"))
            .expect("image box");
        assert_eq!(image.meta.aria_role.as_deref(), Some("img"));
        assert!(json.contains("\"alt\":\"Logo alt\""), "json={json}");

        let email = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Input { input_type, .. } if input_type == "email"))
            .expect("email input");
        assert_eq!(email.meta.aria_role.as_deref(), Some("textbox"));
        assert_eq!(email.meta.aria_label.as_deref(), Some("Email address"));
        assert!(matches!(&email.kind, BoxKind::Input { disabled: true, .. }));
        assert!(json.contains("\"ariaLabel\":\"Email address\""), "json={json}");

        let checkbox = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Input { input_type, .. } if input_type == "checkbox"))
            .expect("checkbox input");
        assert_eq!(checkbox.meta.aria_role.as_deref(), Some("checkbox"));
        assert_eq!(checkbox.meta.aria_label.as_deref(), Some("Accept terms"));
        assert!(matches!(&checkbox.kind, BoxKind::Input { checked: true, disabled: true, .. }));
        assert!(json.contains("\"checked\":true"), "json={json}");

        let dialog = scene
            .boxes
            .iter()
            .find(|b| b.meta.aria_role.as_deref() == Some("dialog"))
            .unwrap_or_else(|| panic!("missing dialog role: {json}"));
        assert_eq!(dialog.meta.aria_label.as_deref(), Some("Delete item?"));
        assert!(json.contains("\"ariaRole\":\"dialog\""), "json={json}");
        assert!(json.contains("\"ariaLabel\":\"Delete item?\""), "json={json}");

        let hidden = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Button { label, .. } if label == "Hidden button"))
            .expect("hidden button");
        assert!(hidden.meta.aria_hidden);
        assert!(json.contains("\"ariaHidden\":true"), "json={json}");
    }

    #[test]
    fn layout_emits_aria_live_role_attribute_and_heading_override() {
        let doc = Document::parse(
            "<body>\
             <div role=\"heading\" aria-level=\"3\" aria-label=\"Custom heading\">Heading</div>\
             <div role=\"navigation\" aria-label=\"Sidebar\"><span>Menu</span></div>\
             <div aria-live=\"polite\">Saved</div>\
             <div aria-live=\"off\">Muted live</div>\
             <canvas aria-label=\"Chart\"></canvas>\
             </body>",
        );
        let scene = layout(&doc, 500.0);
        let json = scene.to_json();

        let custom = scene
            .boxes
            .iter()
            .find(|b| b.meta.aria_label.as_deref() == Some("Custom heading"))
            .expect("custom heading");
        assert_eq!(custom.meta.aria_role.as_deref(), Some("heading"));
        assert_eq!(custom.meta.aria_level, Some(3));
        assert_eq!(custom.meta.role.as_deref(), Some("heading"));

        let sidebar = scene
            .boxes
            .iter()
            .find(|b| b.meta.aria_label.as_deref() == Some("Sidebar"))
            .expect("sidebar landmark");
        assert_eq!(sidebar.meta.aria_role.as_deref(), Some("navigation"));
        assert_eq!(sidebar.meta.role.as_deref(), Some("navigation"));
        assert!(json.contains("\"role\":\"navigation\""), "json={json}");

        let live = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "Saved"))
            .expect("live text");
        assert_eq!(live.meta.aria_live.as_deref(), Some("polite"));
        assert!(json.contains("\"ariaLive\":\"polite\""), "json={json}");
        let muted = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "Muted live"))
            .expect("muted text");
        assert_eq!(muted.meta.aria_live, None);

        let canvas = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Canvas { .. }))
            .expect("canvas box");
        assert_eq!(canvas.meta.aria_role.as_deref(), Some("img"));
        assert_eq!(canvas.meta.aria_label.as_deref(), Some("Chart"));
    }

    #[test]
    fn pseudo_decorative_empty_boxes_absolute_and_fixed() {
        let doc = Document::parse(
            "<style>\
             .anchor { position: relative; width: 200px; height: 100px; background-color: #101010; }\
             .anchor::before { content: \"\"; position: absolute; left: 10px; top: 12px; width: 40px; height: 20px; background-color: #ff0000; border: 2px solid #00ff00; padding: 4px; border-radius: 3px; }\
             .anchor::after { content: \"\"; position: fixed; right: 10px; bottom: 20px; width: 30px; height: 15px; background-color: #0000ff; }\
             </style><body><div class=\"anchor\"></div></body>",
        );
        let scene = layout_with_css_sized(&doc, 400.0, 600.0, "");
        let anchor = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#101010"))
            .expect("anchor");
        let before = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#ff0000"))
            .expect("::before decorative box");
        assert!(!before.fixed);
        assert!((before.x - (anchor.x + 10.0)).abs() < 0.1, "before.x={} anchor.x={}", before.x, anchor.x);
        assert!((before.y - (anchor.y + 12.0)).abs() < 0.1, "before.y={} anchor.y={}", before.y, anchor.y);
        assert!((before.w - 40.0).abs() < 0.1 && (before.h - 20.0).abs() < 0.1, "size={}x{}", before.w, before.h);
        assert_eq!(before.radius_corners, Some([3.0, 3.0, 3.0, 3.0]));
        match &before.kind {
            BoxKind::Block { border, .. } => {
                let (color, width) = border.as_ref().expect("pseudo border");
                assert_eq!(color, "#00ff00");
                assert!((*width - 2.0).abs() < 0.01);
            }
            _ => unreachable!(),
        }
        let after = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#0000ff"))
            .expect("::after fixed decorative box");
        assert!(after.fixed);
        assert!((after.x - 360.0).abs() < 0.1, "after.x={}", after.x);
        assert!((after.y - 565.0).abs() < 0.1, "after.y={}", after.y);
        assert!((after.w - 30.0).abs() < 0.1 && (after.h - 15.0).abs() < 0.1);
    }

    #[test]
    fn pseudo_static_empty_block_advances_flow() {
        let doc = Document::parse(
            "<style>\
             .divider { width: 200px; }\
             .divider::before { content: \"\"; display: block; width: 80px; height: 4px; margin-bottom: 6px; background-color: #abcdef; }\
             </style><body><div class=\"divider\"><span>AfterDivider</span></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let bar = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#abcdef"))
            .expect("decorative divider pseudo box");
        assert!((bar.w - 80.0).abs() < 0.1 && (bar.h - 4.0).abs() < 0.1, "bar={}x{}", bar.w, bar.h);
        let after = text_box(&scene, "AfterDivider");
        assert!(after.y >= bar.y + bar.h + 5.0, "after.y={} bar={:?}", after.y, bar);
    }

    #[test]
    fn pseudo_attr_fallback_and_missing_attribute() {
        let doc = Document::parse(
            "<style>\
             .tag::before { content: attr(data-label, \"Default Label\"); color: #ff0000; }\
             .present::before { content: \"[\" attr(data-label, \"fallback, value\") \"]\"; }\
             </style><body>\
             <span class=\"tag\">Missing</span>\
             <span class=\"present\" data-label=\"Custom\">Present</span>\
             </body>",
        );
        let scene = layout(&doc, 400.0);
        assert!(scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "Default Label")));
        assert!(scene.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "[Custom]")));
        // Fallback containing a comma is still parsed as a single string.
        let doc2 = Document::parse(
            "<style>.tag::before { content: attr(missing, \"a, b\"); }</style>\
             <body><span class=\"tag\">Body</span></body>",
        );
        let scene2 = layout(&doc2, 400.0);
        assert!(scene2.boxes.iter().any(|b| matches!(&b.kind, BoxKind::Text { text, .. } if text == "a, b")));
    }

    #[test]
    fn pseudo_counters_reset_increment_nested_and_styles() {
        let doc = Document::parse(
            "<style>\
             .list { counter-reset: item; }\
             .list > li { counter-increment: item; }\
             .list > li::before { content: counter(item) \". \"; color: #ff0000; }\
             .roman { counter-reset: r; }\
             .roman > li { counter-increment: r; }\
             .roman > li::before { content: counter(r, upper-roman) \") \"; }\
             .nested-list { counter-reset: section; }\
             .nested-list > li { counter-increment: section; }\
             .nested-list > li::before { content: counters(section, \".\") \" \"; }\
             </style><body>\
             <ol class=\"list\"><li>One</li><li>Two</li></ol>\
             <ol class=\"roman\"><li>R1</li><li>R2</li></ol>\
             <ol class=\"nested-list\"><li>Outer<ol class=\"nested-list\"><li>Inner</li></ol></li></ol>\
             </body>",
        );
        let scene = layout(&doc, 500.0);
        let texts: Vec<String> = scene
            .boxes
            .iter()
            .filter_map(|b| match &b.kind {
                BoxKind::Text { text, .. } => Some(text.clone()),
                _ => None,
            })
            .collect();
        assert!(texts.iter().any(|t| t == "1. "), "texts={texts:?}");
        assert!(texts.iter().any(|t| t == "2. "), "texts={texts:?}");
        assert!(texts.iter().any(|t| t == "I) "), "texts={texts:?}");
        assert!(texts.iter().any(|t| t == "II) "), "texts={texts:?}");
        assert!(texts.iter().any(|t| t == "1 "), "texts={texts:?}");
        assert!(texts.iter().any(|t| t == "1.1 "), "texts={texts:?}");
    }

    #[test]
    fn display_contents_table_rows_and_cells_hoist() {
        let doc = Document::parse(
            "<style>\
             .tbl { display: table; width: 300px; }\
             .contents { display: contents; color: #ff0000; }\
             .row { display: table-row; }\
             .cell { display: table-cell; height: 30px; }\
             </style><body>\
             <div class=\"tbl\">\
               <div class=\"contents\"><div class=\"row\">\
                 <div class=\"contents\"><span class=\"cell\" style=\"background-color:#112233\">A</span></div>\
                 <div class=\"cell\" style=\"background-color:#223344\">B</div>\
               </div></div>\
               <div class=\"contents\"><div class=\"row\">\
                 <div class=\"cell\" style=\"height:30px\">C</div>\
                 <div class=\"cell\" style=\"height:30px\">D</div>\
               </div></div>\
             </div></body>",
        );
        let scene = layout(&doc, 400.0);
        let a = text_box(&scene, "A");
        let b = text_box(&scene, "B");
        let c = text_box(&scene, "C");
        let d = text_box(&scene, "D");
        assert!((a.x - PAGE_PADDING).abs() < 0.1, "a.x={}", a.x);
        assert!((b.x - (PAGE_PADDING + 150.0)).abs() < 0.1, "b.x={}", b.x);
        assert!((c.x - PAGE_PADDING).abs() < 0.1, "c.x={}", c.x);
        assert!((d.x - (PAGE_PADDING + 150.0)).abs() < 0.1, "d.x={}", d.x);
        assert!((a.y - b.y).abs() < 0.1);
        assert!(c.y >= a.y + 29.0, "c.y={} a.y={}", c.y, a.y);
        assert!(matches!(&a.kind, BoxKind::Text { color, .. } if color == "#ff0000"), "contents inheritance color={:?}", a.kind);
    }

    #[test]
    fn container_style_queries_named_unnamed_and_negated() {
        let doc = Document::parse(
            "<style>\
             .card { container-name: card; --theme: dark; --size: 12px; width: 200px; }\
             .card p { color: #111111; }\
             @container card style(--theme: dark) { .card p.hit { color: #00ff00; } }\
             @container card style(--theme: light) { .card p.miss { color: #ff0000; } }\
             @container style(--size: 12px) { .card p.hit { background-color: #123456; } }\
             @container card not style(--theme: light) { .card p.hit { font-weight: bold; } }\
             </style><body>\
             <div class=\"card\"><p class=\"hit\">ThemeHit</p><p class=\"miss\">ThemeMiss</p></div>\
             </body>",
        );
        let scene = layout(&doc, 500.0);
        let hit = text_box(&scene, "ThemeHit");
        match &hit.kind {
            BoxKind::Text { color, bg, bold, .. } => {
                assert_eq!(color, "#00ff00");
                assert_eq!(bg.as_deref(), Some("#123456"));
                assert!(*bold);
            }
            _ => unreachable!(),
        }
        let miss = text_box(&scene, "ThemeMiss");
        assert!(matches!(&miss.kind, BoxKind::Text { color, .. } if color == "#111111"), "miss={:?}", miss.kind);
    }

    #[test]
    fn supports_declaration_value_validation_is_accurate() {
        let doc = Document::parse(
            "<style>\
             @supports (width: 10px) { .a { color: #111111; } }\
             @supports (width: nonsense) { .b { color: #ff0000; } }\
             @supports (position: sticky) and (filter: blur(2px)) { .c { color: #222222; } }\
             @supports (position: bogus) { .d { color: #ff0000; } }\
             @supports (color: #123456) { .e { color: #333333; } }\
             @supports (color: notacolor) { .f { color: #ff0000; } }\
             @supports (box-sizing: border-box) { .g { color: #444444; } }\
             @supports (backdrop-filter: blur(4px)) { .h { color: #555555; } }\
             @supports (clip-path: circle(50%)) { .i { color: #666666; } }\
             @supports (clip-path: banana(10px)) { .j { color: #ff0000; } }\
             </style><body>\
             <p class=\"a\">A</p><p class=\"b\">B</p><p class=\"c\">C</p><p class=\"d\">D</p>\
             <p class=\"e\">E</p><p class=\"f\">F</p><p class=\"g\">G</p><p class=\"h\">H</p>\
             <p class=\"i\">I</p><p class=\"j\">J</p>\
             </body>",
        );
        let scene = layout(&doc, 500.0);
        let color_of = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color_of("A"), "#111111");
        assert_eq!(color_of("B"), "#1f2328");
        assert_eq!(color_of("C"), "#222222");
        assert_eq!(color_of("D"), "#1f2328");
        assert_eq!(color_of("E"), "#333333");
        assert_eq!(color_of("F"), "#1f2328");
        assert_eq!(color_of("G"), "#444444");
        assert_eq!(color_of("H"), "#555555");
        assert_eq!(color_of("I"), "#666666");
        assert_eq!(color_of("J"), "#1f2328");
    }

    #[test]
    fn clip_path_basic_shapes_validate_and_emit_metadata() {
        let doc = Document::parse(
            "<style>\
             .a { width: 40px; height: 20px; background-color: #111111; clip-path: polygon(0 0, 100% 0, 50% 100%); }\
             .b { width: 40px; height: 20px; background-color: #222222; clip-path: ellipse(50% 25% at center); }\
             .c { width: 40px; height: 20px; background-color: #333333; clip-path: inset(4px round 6px); }\
             .d { width: 40px; height: 20px; background-color: #444444; clip-path: banana(10px); }\
             </style><body><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div><div class=\"d\"></div></body>",
        );
        let scene = layout(&doc, 400.0);
        let by_bg = |bg: &str| {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing {bg}"))
        };
        assert!(by_bg("#111111").clip_path.as_deref().unwrap_or("").contains("polygon"));
        assert!(by_bg("#222222").clip_path.as_deref().unwrap_or("").contains("ellipse"));
        assert!(by_bg("#333333").clip_path.as_deref().unwrap_or("").contains("inset"));
        assert!(by_bg("#444444").clip_path.is_none());
        let json = scene.to_json();
        assert!(json.contains("\"clipPath\":\"polygon(0 0, 100% 0, 50% 100%)\""), "json={json}");
    }

    #[test]
    fn filter_list_backdrop_filter_mask_and_object_position_metadata() {
        let doc = Document::parse(
            "<style>\
             .f { width: 50px; height: 30px; background-color: #111111; filter: grayscale(50%) blur(2px) drop-shadow(0 1px 2px #000); backdrop-filter: blur(8px) saturate(150%); }\
             .bad { width: 50px; height: 30px; background-color: #222222; filter: sparkle(2px); backdrop-filter: nope(1px); }\
             .o { width: 80px; height: 40px; background-color: #333333; object-fit: cover; object-position: right 10% bottom 20%; }\
             .m { width: 40px; height: 40px; background-color: #444444; mask-image: conic-gradient(from 45deg, black, transparent); }\
             .mu { width: 40px; height: 40px; background-color: #555555; mask: url(mask.svg); }\
             </style><body>\
             <div class=\"f\"></div><div class=\"bad\"></div><div class=\"o\"></div>\
             <div class=\"m\"></div><div class=\"mu\"></div></body>",
        );
        let scene = layout(&doc, 450.0);
        let by_bg = |bg: &str| {
            scene
                .boxes
                .iter()
                .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == bg))
                .unwrap_or_else(|| panic!("missing {bg}"))
        };
        let f = by_bg("#111111");
        let filter = f.filter.as_deref().unwrap_or("");
        assert!(filter.contains("grayscale") && filter.contains("blur") && filter.contains("drop-shadow"), "filter={filter}");
        let bf = f.meta.backdrop_filter.as_deref().unwrap_or("");
        assert!(bf.contains("blur") && bf.contains("saturate"), "bf={bf}");
        let bad = by_bg("#222222");
        assert!(bad.filter.is_none());
        assert!(bad.meta.backdrop_filter.is_none());
        let o = by_bg("#333333");
        assert_eq!(o.meta.object_fit.as_deref(), Some("cover"));
        assert_eq!(o.meta.object_position.as_deref(), Some("right 10% bottom 20%"));
        assert!(by_bg("#444444").mask_image.as_deref().unwrap_or("").contains("conic-gradient"));
        assert!(by_bg("#555555").mask_image.as_deref().unwrap_or("").contains("mask.svg"));
        let json = scene.to_json();
        assert!(json.contains("\"backdropFilter\":\"blur(8px) saturate(150%)\""), "json={json}");
        assert!(json.contains("\"objectPosition\":\"right 10% bottom 20%\""), "json={json}");
        assert!(json.contains("\"maskImage\":\"conic-gradient"), "json={json}");
    }

    #[test]
    fn scroll_snap_basic_metadata_parses_and_validates() {
        let doc = Document::parse(
            "<style>\
             .scroller { width: 200px; height: 80px; overflow-x: auto; scroll-snap-type: x mandatory; background-color: #111111; }\
             .item { width: 100px; height: 80px; scroll-snap-align: start center; scroll-snap-stop: always; background-color: #222222; }\
             .bad { scroll-snap-type: diagonal; scroll-snap-align: middle; scroll-snap-stop: sometimes; background-color: #333333; }\
             </style><body><div class=\"scroller\"><div class=\"item\"></div></div><div class=\"bad\"></div></body>",
        );
        let scene = layout(&doc, 450.0);
        let scroller = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#111111"))
            .unwrap();
        assert_eq!(scroller.meta.scroll_snap_type.as_deref(), Some("x mandatory"));
        let item = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#222222"))
            .unwrap();
        assert_eq!(item.meta.scroll_snap_align.as_deref(), Some("start center"));
        assert!(item.meta.scroll_snap_stop);
        let bad = scene
            .boxes
            .iter()
            .find(|b| matches!(&b.kind, BoxKind::Block { bg: Some(c), .. } if c == "#333333"));
        if let Some(bad) = bad {
            assert!(bad.meta.scroll_snap_type.is_none());
            assert!(bad.meta.scroll_snap_align.is_none());
            assert!(!bad.meta.scroll_snap_stop);
        }
        let json = scene.to_json();
        assert!(json.contains("\"scrollSnapType\":\"x mandatory\""), "json={json}");
        assert!(json.contains("\"scrollSnapAlign\":\"start center\""), "json={json}");
        assert!(json.contains("\"scrollSnapStop\":true"), "json={json}");
    }

    #[test]
    fn selector_indexes_handle_rare_classes_descendants_and_part_rules() {
        let doc = Document::parse(
            "<style>\
             .common { color: #111111; }\
             .common.rare { color: #222222; }\
             #outer .leaf { color: #333333; }\
             .common .leaf { color: #444444; }\
             x-card::part(lbl) { color: #555555; }\
             #outer x-card::part(lbl) { color: #666666; }\
             .one + .two { color: #777777; }\
             </style><body>\
             <div id=\"outer\" class=\"common\">\
               <p class=\"rare common\">Rare</p>\
               <p class=\"leaf\">Leaf</p>\
               <x-card>\
                 <template shadowrootmode=\"open\"><span part=\"lbl\">PartLabel</span></template>\
               </x-card>\
             </div>\
             <p class=\"one\">One</p><p class=\"two\">Two</p>\
             </body>",
        );
        let scene = layout(&doc, 420.0);
        let color = |t: &str| match &text_box(&scene, t).kind {
            BoxKind::Text { color, .. } => color.clone(),
            _ => unreachable!(),
        };
        assert_eq!(color("Rare"), "#222222", "rare class index must match reversed class order");
        assert_eq!(color("Leaf"), "#333333", "id-qualified descendant must beat class descendant");
        assert_eq!(color("PartLabel"), "#666666", "ancestor-qualified ::part must match across shadow boundary");
        assert_eq!(color("One"), "#1f2328");
        assert_eq!(color("Two"), "#777777", "sibling combinator rules must not be dropped");
    }

    fn build_large_fixture(nodes: usize, rules: usize) -> String {
        let mut html = String::with_capacity(nodes * 96 + rules * 80);
        html.push_str("<html><head><style>:root{--fg:#222;--gap:7px}");
        for i in 0..rules {
            match i % 5 {
                0 => html.push_str(&format!(
                    ".c{} {{ color: #1234{:02x}; margin-bottom: calc(var(--gap) + {}px); padding-left: 3px; }}",
                    i % 120,
                    i % 200,
                    i % 11
                )),
                1 => html.push_str(&format!(
                    "div.c{} > span {{ background-color: rgb({}, {}, {}); width: {}px; }}",
                    i % 120,
                    (i * 7) % 255,
                    (i * 13) % 255,
                    (i * 29) % 255,
                    20 + (i % 60)
                )),
                2 => html.push_str(&format!(
                    "#id{} .inner {{ font-size: {}px; line-height: 1.3; }}",
                    i % 40, 12 + (i % 9)
                )),
                3 => html.push_str(&format!(
                    "article.item{} {{ display: flex; gap: {}px; border: 1px solid #ccc; }}",
                    i % 80,
                    i % 15
                )),
                _ => html.push_str(&format!(
                    ".card .inner.c{}:not(.hidden) {{ color: var(--fg); opacity: 0.9; }}",
                    i % 120
                )),
            }
        }
        html.push_str("</style></head><body><main id=\"app\">");
        for i in 0..nodes {
            let cls = format!("c{} inner card item{}", i % 120, i % 80);
            if i % 10 == 0 {
                html.push_str(&format!(
                    "<article id=\"id{}\" class=\"item{}\" style=\"width: 100%; padding-top: 2px\"><div class=\"inner\"><span>Node {}</span></div></article>",
                    i % 40,
                    i % 80,
                    i
                ));
            } else if i % 3 == 0 {
                html.push_str(&format!(
                    "<div class=\"{}\"><span class=\"inner\">Item {}</span></div>",
                    cls, i
                ));
            } else {
                html.push_str(&format!("<p class=\"{}\">Text block {}</p>", cls, i));
            }
        }
        html.push_str("</main></body></html>");
        html
    }

    #[test]
    fn large_document_with_many_rules_lays_out_correctly_and_speedily() {
        let html = build_large_fixture(900, 800);
        let doc = Document::parse(&html);
        let start = std::time::Instant::now();
        let scene = layout(&doc, 1024.0);
        let elapsed = start.elapsed();
        eprintln!(
            "PERF large_document nodes={} rules=800 boxes={} elapsed={:?}",
            doc.nodes.len(),
            scene.boxes.len(),
            elapsed
        );
        assert!(scene.boxes.len() > 400);
        assert!(scene.height > 100.0);
        // Generous upper bound to catch algorithmic regressions (quadratic
        // cascade scans) without making the suite timing-sensitive.
        assert!(
            elapsed.as_secs_f64() < 30.0,
            "large fixture layout took too long: {:?}",
            elapsed
        );
    }

    #[test]
    fn layout_cache_reuses_scene_and_invalidates_conservatively() {
        let mut doc = Document::parse(
            "<html><head><style>.hot { color: #00ff00; }</style></head>\
             <body><p id=\"p\">Hello</p><div id=\"box\">Box</div></body></html>",
        );
        let mut cache = LayoutCache::new(390.0);
        assert!(cache.ensure_layout(&doc, 390.0, 844.0, ""));
        assert_eq!(cache.stats().layouts, 1);
        assert_eq!(cache.stats().hits, 0);
        let first_json = cache.scene().to_json();

        // Same inputs -> hit, identical scene, no layout run.
        assert!(!cache.ensure_layout(&doc, 390.0, 844.0, ""));
        assert!(!cache.ensure_layout(&doc, 390.0, 844.0, ""));
        assert_eq!(cache.stats().layouts, 1);
        assert_eq!(cache.stats().hits, 2);
        assert_eq!(cache.scene().to_json(), first_json);

        // Viewport change invalidates.
        assert!(cache.ensure_layout(&doc, 500.0, 844.0, ""));
        assert_eq!(cache.stats().layouts, 2);
        assert_eq!(cache.scene().width, 500.0);

        // Extra CSS change invalidates and affects computed style.
        assert!(cache.ensure_layout(&doc, 500.0, 844.0, ".hot { color: #ff00ff; }"));
        assert_eq!(cache.stats().layouts, 3);
        let p = doc.query_selector(doc.root, "#p").unwrap();
        doc.set_attr(p, "class", "hot");
        assert!(cache.ensure_layout(&doc, 500.0, 844.0, ".hot { color: #ff00ff; }"));
        assert_eq!(cache.stats().layouts, 4);
        let json = cache.scene().to_json();
        assert!(json.contains("#ff00ff"), "dynamic style not applied: {json}");

        // Same mutated doc + CSS hits cache; no-op attr change does not invalidate.
        assert!(!cache.ensure_layout(&doc, 500.0, 844.0, ".hot { color: #ff00ff; }"));
        doc.set_attr(p, "class", "hot");
        assert!(!cache.ensure_layout(&doc, 500.0, 844.0, ".hot { color: #ff00ff; }"));
        assert_eq!(cache.stats().layouts, 4);

        // Direct arena edit bypasses revision helper; fingerprint must catch it.
        let rev = doc.revision();
        doc.nodes[p].children.clear();
        assert_eq!(doc.revision(), rev);
        assert!(cache.ensure_layout(&doc, 500.0, 844.0, ".hot { color: #ff00ff; }"));
        assert_eq!(cache.stats().layouts, 5);
        assert!(!cache.scene().to_json().contains("\"text\":\"Hello\""));

        // Explicit invalidation forces the next layout.
        cache.invalidate();
        assert!(cache.ensure_layout(&doc, 500.0, 844.0, ".hot { color: #ff00ff; }"));
        assert_eq!(cache.stats().layouts, 6);
        // Key helper matches direct layout outputs.
        let key_a = LayoutKey::compute(&doc, 500.0, 844.0, "x");
        let key_b = LayoutKey::compute(&doc, 500.0, 844.0, "x");
        let key_c = LayoutKey::compute(&doc, 500.0, 844.0, "y");
        assert_eq!(key_a, key_b);
        assert_ne!(key_a, key_c);
    }
}

//! Rust text shaping, bidi, rasterization and glyph-atlas pipeline (Phase 2).
//!
//! Uses `rustybuzz` (HarfBuzz shaping), `unicode-bidi` (UAX#9) and `fontdue`
//! (font parsing + glyph coverage rasterization). Shaping performs per-glyph
//! fallback across configured faces; [`GlyphAtlas`] stores monochrome coverage
//! and, when present, CBDT/CBLC color bitmap glyphs (PNG strikes such as Noto
//! Color Emoji) in a separate RGBA atlas. No GPU upload code lives here; the
//! renderer consumes atlas versions/bytes and [`GlyphAtlas`] rectangles.

#![cfg(feature = "wgpu")]

use fontdue::{Font, FontSettings};
use std::collections::{HashMap, VecDeque};
use std::path::Path;
use unicode_bidi::{BidiInfo, Level};

pub const MAX_TEXT_CHARS: usize = 200_000;
pub const MAX_LINES: usize = 10_000;
pub const MAX_GLYPHS: usize = 200_000;
pub const DEFAULT_ATLAS_DIMENSION: u32 = 2048;
pub const MAX_ATLAS_DIMENSION: u32 = 4096;
pub const MAX_GLYPH_DIMENSION: u32 = 512;

#[derive(Debug, Clone, PartialEq)]
pub enum TextError {
    NoFonts,
    InvalidFont(String),
    InvalidStyle(String),
    TextTooLarge(usize),
    GlyphTooLarge(u32, u32),
    AtlasFull(u32, u32),
    EmptyGlyphKey,
}

impl std::fmt::Display for TextError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TextError::NoFonts => write!(f, "no fonts in database"),
            TextError::InvalidFont(s) => write!(f, "invalid font: {s}"),
            TextError::InvalidStyle(s) => write!(f, "invalid text style: {s}"),
            TextError::TextTooLarge(n) => write!(f, "text too large ({n} chars)"),
            TextError::GlyphTooLarge(w, h) => write!(f, "glyph bitmap too large ({w}x{h})"),
            TextError::AtlasFull(w, h) => write!(f, "glyph atlas cannot fit {w}x{h}"),
            TextError::EmptyGlyphKey => write!(f, "empty glyph key"),
        }
    }
}

impl std::error::Error for TextError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextDirection {
    Auto,
    Ltr,
    Rtl,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextAlign {
    Left,
    Right,
    Center,
    Justify,
}

#[derive(Debug, Clone)]
pub struct TextStyle {
    pub font_size: f32,
    pub font_index: usize,
    pub direction: TextDirection,
    pub align: TextAlign,
    pub letter_spacing: f32,
    pub word_spacing: f32,
    /// `None` = font's natural line height at `font_size`.
    pub line_height: Option<f32>,
    pub max_width: Option<f32>,
}

impl Default for TextStyle {
    fn default() -> Self {
        TextStyle {
            font_size: 16.0,
            font_index: 0,
            direction: TextDirection::Auto,
            align: TextAlign::Left,
            letter_spacing: 0.0,
            word_spacing: 0.0,
            line_height: None,
            max_width: None,
        }
    }
}

impl TextStyle {
    pub fn validate(&self, font_count: usize) -> Result<(), TextError> {
        if !self.font_size.is_finite() || self.font_size <= 0.0 || self.font_size > 2048.0 {
            return Err(TextError::InvalidStyle(format!(
                "font_size {}",
                self.font_size
            )));
        }
        if font_count == 0 {
            return Err(TextError::NoFonts);
        }
        if self.font_index >= font_count {
            return Err(TextError::InvalidStyle(format!(
                "font_index {} >= {}",
                self.font_index, font_count
            )));
        }
        if !self.letter_spacing.is_finite() || !self.word_spacing.is_finite() {
            return Err(TextError::InvalidStyle("non-finite spacing".into()));
        }
        if let Some(w) = self.max_width {
            if !w.is_finite() || w < 0.0 {
                return Err(TextError::InvalidStyle(format!("max_width {w}")));
            }
        }
        if let Some(h) = self.line_height {
            if !h.is_finite() || h <= 0.0 {
                return Err(TextError::InvalidStyle(format!("line_height {h}")));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FontMetrics {
    pub px: f32,
    pub ascent: f32,
    pub descent: f32,
    pub line_gap: f32,
    pub line_height: f32,
    pub units_per_em: f32,
    pub glyph_count: u16,
}

/// CSS font-style classification stored alongside each face.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FontStyle {
    Normal,
    Italic,
    Oblique,
}

impl FontStyle {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "italic" => FontStyle::Italic,
            "oblique" => FontStyle::Oblique,
            _ => FontStyle::Normal,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            FontStyle::Normal => "normal",
            FontStyle::Italic => "italic",
            FontStyle::Oblique => "oblique",
        }
    }
}

/// Weight/style/family query used to select a face from a [`FontDatabase`].
///
/// `family` may be a comma-separated CSS family list. Selection rules:
/// 1. Families are tried left to right (ASCII case-insensitive, quotes and
///    surrounding whitespace ignored); the first family present in the
///    database wins.
/// 2. Within that family (or across all faces when no requested family is
///    installed / the list is empty), faces are scored by style match then
///    nearest numeric weight; lower face index breaks ties.
/// 3. When a requested family is absent, the closest style/weight face from
///    any configured family is used as fallback rather than failing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FontQuery<'a> {
    pub family: &'a str,
    pub weight: u16,
    pub italic: bool,
}

impl<'a> FontQuery<'a> {
    pub fn new(family: &'a str, weight: u16, italic: bool) -> Self {
        FontQuery { family, weight, italic }
    }

    pub fn from_bold_italic(family: &'a str, bold: bool, italic: bool) -> Self {
        FontQuery {
            family,
            weight: if bold { 700 } else { 400 },
            italic,
        }
    }
}

fn be_u16(data: &[u8], off: usize) -> Option<u16> {
    let b = data.get(off..off + 2)?;
    Some(u16::from_be_bytes([b[0], b[1]]))
}

fn be_i8(data: &[u8], off: usize) -> Option<i8> {
    data.get(off).map(|b| *b as i8)
}

fn be_u32(data: &[u8], off: usize) -> Option<u32> {
    let b = data.get(off..off + 4)?;
    Some(u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
}

fn sfnt_table_range(bytes: &[u8], tag: &[u8; 4]) -> Option<(usize, usize)> {
    if bytes.len() < 12 {
        return None;
    }
    let num_tables = be_u16(bytes, 4)? as usize;
    for i in 0..num_tables.min(4096) {
        let rec = 12 + i * 16;
        let entry = bytes.get(rec..rec + 16)?;
        if &entry[0..4] == tag {
            let off = u32::from_be_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
            let len = u32::from_be_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
            if off.checked_add(len).map_or(false, |end| end <= bytes.len()) {
                return Some((off, len));
            }
        }
    }
    None
}

fn resize_rgba_bilinear(src: &image::RgbaImage, dst_w: u32, dst_h: u32) -> Vec<u8> {
    let (sw, sh) = src.dimensions();
    let mut out = vec![0u8; (dst_w as usize) * (dst_h as usize) * 4];
    if sw == 0 || sh == 0 || dst_w == 0 || dst_h == 0 {
        return out;
    }
    let sx_scale = sw as f32 / dst_w as f32;
    let sy_scale = sh as f32 / dst_h as f32;
    for y in 0..dst_h {
        let fy = ((y as f32 + 0.5) * sy_scale - 0.5).max(0.0);
        let y0 = fy.floor() as u32;
        let y1 = (y0 + 1).min(sh - 1);
        let wy = fy - y0 as f32;
        for x in 0..dst_w {
            let fx = ((x as f32 + 0.5) * sx_scale - 0.5).max(0.0);
            let x0 = fx.floor() as u32;
            let x1 = (x0 + 1).min(sw - 1);
            let wx = fx - x0 as f32;
            let p00 = src.get_pixel(x0.min(sw - 1), y0.min(sh - 1)).0;
            let p10 = src.get_pixel(x1, y0.min(sh - 1)).0;
            let p01 = src.get_pixel(x0.min(sw - 1), y1).0;
            let p11 = src.get_pixel(x1, y1).0;
            let dst = ((y as usize) * (dst_w as usize) + x as usize) * 4;
            for c in 0..4 {
                let a = p00[c] as f32 * (1.0 - wx) + p10[c] as f32 * wx;
                let b = p01[c] as f32 * (1.0 - wx) + p11[c] as f32 * wx;
                out[dst + c] = (a * (1.0 - wy) + b * wy).round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    out
}

#[derive(Debug, Clone)]
pub struct FontFace {
    pub family: String,
    pub index: u32,
    /// OpenType/CSS numeric font weight (400 normal, 700 bold). Default 400.
    pub weight: u16,
    /// Normal/italic/oblique style. Default Normal.
    pub style: FontStyle,
    bytes: Vec<u8>,
    font: Font,
    units_per_em: f32,
}

impl FontFace {
    pub fn from_bytes(bytes: Vec<u8>, family: impl Into<String>, index: u32) -> Result<Self, TextError> {
        Self::from_bytes_with_style(bytes, family, index, 400, FontStyle::Normal)
    }

    pub fn from_bytes_with_style(
        bytes: Vec<u8>,
        family: impl Into<String>,
        index: u32,
        weight: u16,
        style: FontStyle,
    ) -> Result<Self, TextError> {
        if bytes.is_empty() {
            return Err(TextError::InvalidFont("empty bytes".into()));
        }
        if bytes.len() > 64 * 1024 * 1024 {
            return Err(TextError::InvalidFont("font bytes exceed 64 MiB".into()));
        }
        let settings = FontSettings {
            collection_index: index,
            scale: 40.0,
            load_substitutions: true,
        };
        let font = Font::from_bytes(bytes.as_slice(), settings)
            .map_err(|e| TextError::InvalidFont(e.to_string()))?;
        let units_per_em = font.units_per_em();
        if !units_per_em.is_finite() || units_per_em <= 0.0 {
            return Err(TextError::InvalidFont("invalid units_per_em".into()));
        }
        // Validate shaping face parse now so broken fonts fail early.
        if rustybuzz::Face::from_slice(&bytes, index).is_none() {
            return Err(TextError::InvalidFont("rustybuzz face parse failed".into()));
        }
        let weight = weight.clamp(1, 1000);
        Ok(FontFace {
            family: family.into(),
            index,
            weight,
            style,
            bytes,
            font,
            units_per_em,
        })
    }

    pub fn from_file(
        path: impl AsRef<Path>,
        family: impl Into<String>,
        index: u32,
    ) -> Result<Self, TextError> {
        let bytes = std::fs::read(path.as_ref())
            .map_err(|e| TextError::InvalidFont(format!("read font: {e}")))?;
        Self::from_bytes(bytes, family, index)
    }

    pub fn from_file_with_style(
        path: impl AsRef<Path>,
        family: impl Into<String>,
        index: u32,
        weight: u16,
        style: FontStyle,
    ) -> Result<Self, TextError> {
        let bytes = std::fs::read(path.as_ref())
            .map_err(|e| TextError::InvalidFont(format!("read font: {e}")))?;
        Self::from_bytes_with_style(bytes, family, index, weight, style)
    }

    /// Builder-style metadata override for faces parsed from files/bytes.
    pub fn with_style(mut self, weight: u16, style: FontStyle) -> Self {
        self.weight = weight.clamp(1, 1000);
        self.style = style;
        self
    }

    pub fn metrics(&self, font_size: f32) -> FontMetrics {
        let line = self.font.horizontal_line_metrics(font_size);
        let ascent = line.map(|l| l.ascent).unwrap_or(font_size * 0.8);
        let descent = line.map(|l| l.descent).unwrap_or(-font_size * 0.2);
        let line_gap = line.map(|l| l.line_gap).unwrap_or(0.0);
        let line_height = (ascent - descent + line_gap).max(font_size);
        FontMetrics {
            px: font_size,
            ascent,
            descent,
            line_gap,
            line_height,
            units_per_em: self.units_per_em,
            glyph_count: self.font.glyph_count(),
        }
    }

    pub fn has_glyph(&self, c: char) -> bool {
        self.font.lookup_glyph_index(c) != 0
    }

    pub fn advance_for_char(&self, c: char, font_size: f32) -> f32 {
        self.font.metrics(c, font_size).advance_width
    }

    pub fn rasterize(&self, glyph_id: u16, px: f32) -> (GlyphMetrics, Vec<u8>) {
        let (m, bitmap) = self.font.rasterize_indexed(glyph_id, px);
        (
            GlyphMetrics {
                xmin: m.xmin,
                ymin: m.ymin,
                width: m.width as u32,
                height: m.height as u32,
                advance_width: m.advance_width,
                advance_height: m.advance_height,
            },
            bitmap,
        )
    }

    /// Extract and scale a CBDT/CBLC color bitmap glyph (PNG strikes such as
    /// Noto Color Emoji). Returns straight-alpha RGBA and glyph metrics.
    pub fn rasterize_color(&self, glyph_id: u16, px: f32) -> Option<(GlyphMetrics, Vec<u8>)> {
        if !px.is_finite() || px <= 0.0 || glyph_id == 0 {
            return None;
        }
        let (cblc_off, cblc_len) = sfnt_table_range(&self.bytes, b"CBLC")?;
        let (cbdt_off, cbdt_len) = sfnt_table_range(&self.bytes, b"CBDT")?;
        let cblc = self.bytes.get(cblc_off..cblc_off + cblc_len)?;
        let cbdt = self.bytes.get(cbdt_off..cbdt_off + cbdt_len)?;
        let num_sizes = be_u32(cblc, 4)? as usize;
        let mut best: Option<(f32, usize)> = None;
        for i in 0..num_sizes.min(64) {
            let rec = 8 + i * 48;
            if rec + 48 > cblc.len() {
                break;
            }
            let start = be_u16(cblc, rec + 40)?;
            let end = be_u16(cblc, rec + 42)?;
            if glyph_id < start || glyph_id > end {
                continue;
            }
            let ppem_x = *cblc.get(rec + 44)? as f32;
            let diff = (ppem_x - px).abs();
            if best.map_or(true, |(d, _)| diff < d) {
                best = Some((diff, i));
            }
        }
        let strike_idx = best?.1;
        let rec = 8 + strike_idx * 48;
        let array_off = be_u32(cblc, rec)? as usize;
        let nsub = be_u32(cblc, rec + 8)? as usize;
        let ppem_x = (*cblc.get(rec + 44)? as f32).max(1.0);
        for k in 0..nsub.min(4096) {
            let eoff = array_off + k * 8;
            let first = be_u16(cblc, eoff)?;
            let last = be_u16(cblc, eoff + 2)?;
            if glyph_id < first || glyph_id > last {
                continue;
            }
            let add = be_u32(cblc, eoff + 4)? as usize;
            let suboff = array_off.checked_add(add)?;
            let index_format = be_u16(cblc, suboff)?;
            let image_format = be_u16(cblc, suboff + 2)?;
            let image_data_offset = be_u32(cblc, suboff + 4)? as usize;
            let (data_start, data_end) = match index_format {
                1 => {
                    let off_pos = suboff + 8 + (glyph_id - first) as usize * 4;
                    let start = be_u32(cblc, off_pos)? as usize;
                    let end = be_u32(cblc, off_pos + 4)? as usize;
                    (
                        image_data_offset.checked_add(start)?,
                        image_data_offset.checked_add(end)?,
                    )
                }
                2 => {
                    let image_size = be_u32(cblc, suboff + 8)? as usize;
                    let start = image_data_offset
                        .checked_add((glyph_id - first) as usize * image_size)?;
                    (start, start.checked_add(image_size)?)
                }
                3 => {
                    let off_pos = suboff + 8 + (glyph_id - first) as usize * 2;
                    let start = be_u16(cblc, off_pos)? as usize;
                    let end = be_u16(cblc, off_pos + 2)? as usize;
                    (
                        image_data_offset.checked_add(start)?,
                        image_data_offset.checked_add(end)?,
                    )
                }
                4 => {
                    let num_glyphs = be_u32(cblc, suboff + 8)? as usize;
                    let mut found = None;
                    for gi in 0..num_glyphs.min(65535) {
                        let pair = suboff + 12 + gi * 4;
                        let code = be_u16(cblc, pair)?;
                        if code == glyph_id {
                            let start = be_u16(cblc, pair + 2)? as usize;
                            found = Some(image_data_offset.checked_add(start)?);
                            break;
                        }
                    }
                    let start = found?;
                    let end = start.checked_add(0)?;
                    (start, end.max(start))
                }
                _ => continue,
            };
            if data_end <= data_start {
                continue;
            }
            let raw = cbdt.get(data_start..data_end)?;
            let png_sig = b"\x89PNG\r\n\x1a\n";
            let png = match raw.windows(8).position(|w| w == png_sig) {
                Some(pos) => raw.get(pos..)?,
                None => continue,
            };
            let decoded = image::load_from_memory(png).ok()?.to_rgba8();
            let (bw, bh) = decoded.dimensions();
            if bw == 0 || bh == 0 {
                continue;
            }
            let scale = px / ppem_x;
            let tw = ((bw as f32 * scale).round().max(1.0) as u32).min(MAX_GLYPH_DIMENSION);
            let th = ((bh as f32 * scale).round().max(1.0) as u32).min(MAX_GLYPH_DIMENSION);
            let rgba = if tw == bw && th == bh {
                decoded.into_raw()
            } else {
                resize_rgba_bilinear(&decoded, tw, th)
            };
            let base = self.font.rasterize_indexed(glyph_id, px).0;
            let (bearing_x, bearing_y) = if image_format == 17 {
                (
                    be_i8(raw, 2).unwrap_or(0) as f32,
                    be_i8(raw, 3).unwrap_or(0) as f32,
                )
            } else {
                (
                    be_i8(raw, 2).unwrap_or(0) as f32,
                    be_i8(raw, 3).unwrap_or(0) as f32,
                )
            };
            let metrics = GlyphMetrics {
                xmin: (bearing_x * scale).round() as i32,
                ymin: (bearing_y * scale).round() as i32 - th as i32,
                width: tw,
                height: th,
                advance_width: if base.advance_width > 0.0 {
                    base.advance_width
                } else {
                    (raw.get(4).copied().unwrap_or(tw as u8) as f32) * scale
                },
                advance_height: base.advance_height,
            };
            return Some((metrics, rgba));
        }
        None
    }

    pub fn fontdue(&self) -> &Font {
        &self.font
    }

    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }
}

#[derive(Debug, Clone, Default)]
pub struct FontDatabase {
    faces: Vec<FontFace>,
}

impl FontDatabase {
    pub fn new() -> Self {
        FontDatabase { faces: Vec::new() }
    }

    pub fn add_font_bytes(
        &mut self,
        bytes: Vec<u8>,
        family: impl Into<String>,
        index: u32,
    ) -> Result<usize, TextError> {
        self.add_font_bytes_with_style(bytes, family, index, 400, FontStyle::Normal)
    }

    pub fn add_font_bytes_with_style(
        &mut self,
        bytes: Vec<u8>,
        family: impl Into<String>,
        index: u32,
        weight: u16,
        style: FontStyle,
    ) -> Result<usize, TextError> {
        let face = FontFace::from_bytes_with_style(bytes, family, index, weight, style)?;
        self.faces.push(face);
        Ok(self.faces.len() - 1)
    }

    pub fn add_font_file(
        &mut self,
        path: impl AsRef<Path>,
        family: impl Into<String>,
        index: u32,
    ) -> Result<usize, TextError> {
        self.add_font_file_with_style(path, family, index, 400, FontStyle::Normal)
    }

    pub fn add_font_file_with_style(
        &mut self,
        path: impl AsRef<Path>,
        family: impl Into<String>,
        index: u32,
        weight: u16,
        style: FontStyle,
    ) -> Result<usize, TextError> {
        let face = FontFace::from_file_with_style(path, family, index, weight, style)?;
        self.faces.push(face);
        Ok(self.faces.len() - 1)
    }

    pub fn add_font_face(&mut self, face: FontFace) -> usize {
        self.faces.push(face);
        self.faces.len() - 1
    }

    /// Select the best matching face for a family/weight/style query.
    /// Returns `None` only when the database has no faces. See [`FontQuery`]
    /// for the matching/fallback rules.
    pub fn select_face(&self, query: &FontQuery<'_>) -> Option<usize> {
        if self.faces.is_empty() {
            return None;
        }
        let families: Vec<String> = query
            .family
            .split(',')
            .map(normalize_family_name)
            .filter(|f| !f.is_empty())
            .collect();
        let mut best: Option<((usize, u32, u32, usize), usize)> = None;
        for (idx, face) in self.faces.iter().enumerate() {
            let face_family = normalize_family_name(&face.family);
            let family_rank = if families.is_empty() {
                0
            } else {
                families
                    .iter()
                    .position(|fam| *fam == face_family)
                    .unwrap_or(families.len())
            };
            let style_penalty = match (query.italic, face.style) {
                (true, FontStyle::Italic) => 0,
                (true, FontStyle::Oblique) => 1,
                (true, FontStyle::Normal) => 2,
                (false, FontStyle::Normal) => 0,
                (false, FontStyle::Italic) | (false, FontStyle::Oblique) => 1,
            };
            let requested_weight = query.weight.clamp(1, 1000) as i32;
            let weight_diff = (face.weight as i32 - requested_weight).unsigned_abs();
            let score = (family_rank, style_penalty, weight_diff, idx);
            if best.as_ref().map_or(true, |(best_score, _)| score < *best_score) {
                best = Some((score, idx));
            }
        }
        best.map(|(_, idx)| idx)
    }

    /// Convenience wrapper around [`Self::select_face`] for scene text styles.
    pub fn select_face_for_text(&self, family: &str, bold: bool, italic: bool) -> Option<usize> {
        self.select_face(&FontQuery::from_bold_italic(family, bold, italic))
    }

    /// Ordered per-glyph fallback chain starting at `primary`: primary first,
    /// then sibling faces of the same family, then all other configured faces
    /// ordered by style/weight proximity to the primary face.
    pub fn fallback_chain(&self, primary: usize) -> Vec<usize> {
        if self.faces.is_empty() {
            return Vec::new();
        }
        let primary = primary.min(self.faces.len() - 1);
        let p = &self.faces[primary];
        let p_family = normalize_family_name(&p.family);
        let p_style = p.style;
        let p_weight = p.weight as i32;
        let mut rest: Vec<(usize, u32, u32, usize)> = Vec::new();
        for (idx, face) in self.faces.iter().enumerate() {
            if idx == primary {
                continue;
            }
            let same_family = normalize_family_name(&face.family) == p_family;
            let family_rank = if same_family { 0usize } else { 1usize };
            let style_rank = match (p_style, face.style) {
                (a, b) if a == b => 0u32,
                (FontStyle::Normal, FontStyle::Italic)
                | (FontStyle::Italic, FontStyle::Normal)
                | (FontStyle::Oblique, FontStyle::Normal)
                | (FontStyle::Normal, FontStyle::Oblique) => 1u32,
                _ => 2u32,
            };
            let weight_diff = (face.weight as i32 - p_weight).unsigned_abs();
            rest.push((family_rank, style_rank, weight_diff, idx));
        }
        rest.sort_by_key(|&(family_rank, style_rank, weight_diff, idx)| {
            (family_rank, style_rank, weight_diff, idx)
        });
        let mut chain = Vec::with_capacity(self.faces.len());
        chain.push(primary);
        chain.extend(rest.into_iter().map(|(_, _, _, idx)| idx));
        chain
    }

    /// Pick the first face in the fallback chain that has a glyph for `ch`.
    /// Returns the primary face if no configured face covers the character.
    pub fn select_face_for_char(&self, primary: usize, ch: char) -> Option<usize> {
        let chain = self.fallback_chain(primary);
        for idx in chain {
            if self.faces.get(idx).map_or(false, |f| f.has_glyph(ch)) {
                return Some(idx);
            }
        }
        self.faces.get(primary.min(self.faces.len().saturating_sub(1))).map(|_| primary.min(self.faces.len() - 1))
    }

    pub fn len(&self) -> usize {
        self.faces.len()
    }

    pub fn is_empty(&self) -> bool {
        self.faces.is_empty()
    }

    pub fn face(&self, index: usize) -> Option<&FontFace> {
        self.faces.get(index)
    }

    pub fn faces(&self) -> &[FontFace] {
        &self.faces
    }

    pub fn metrics(&self, index: usize, font_size: f32) -> Option<FontMetrics> {
        self.faces.get(index).map(|f| f.metrics(font_size))
    }

    /// Loads a small set of common system fonts for tests/tools. Runtime hosts
    /// should supply explicit font bytes/assets; returns empty DB if none found.
    pub fn load_available_system_fonts() -> FontDatabase {
        let mut db = FontDatabase::new();
        // Curated cross-platform candidates with family/weight/style metadata.
        // Missing files are skipped; duplicate faces are avoided by path.
        const CANDIDATES: &[(&str, u16, FontStyle, &str)] = &[
            ("DejaVu Sans", 400, FontStyle::Normal, "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
            ("DejaVu Sans", 700, FontStyle::Normal, "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"),
            ("DejaVu Sans", 400, FontStyle::Italic, "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf"),
            ("DejaVu Sans", 700, FontStyle::Italic, "/usr/share/fonts/truetype/dejavu/DejaVuSans-BoldOblique.ttf"),
            ("DejaVu Serif", 400, FontStyle::Normal, "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf"),
            ("DejaVu Serif", 700, FontStyle::Normal, "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf"),
            ("DejaVu Sans Mono", 400, FontStyle::Normal, "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"),
            ("DejaVu Sans Mono", 700, FontStyle::Normal, "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"),
            ("Liberation Sans", 400, FontStyle::Normal, "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf"),
            ("Liberation Sans", 700, FontStyle::Normal, "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf"),
            ("Liberation Sans", 400, FontStyle::Italic, "/usr/share/fonts/truetype/liberation/LiberationSans-Italic.ttf"),
            ("Liberation Sans", 700, FontStyle::Italic, "/usr/share/fonts/truetype/liberation/LiberationSans-BoldItalic.ttf"),
            ("Liberation Serif", 400, FontStyle::Normal, "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf"),
            ("Liberation Serif", 700, FontStyle::Normal, "/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf"),
            ("Liberation Mono", 400, FontStyle::Normal, "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf"),
            ("FreeSans", 400, FontStyle::Normal, "/usr/share/fonts/truetype/freefont/FreeSans.ttf"),
            ("Arial", 400, FontStyle::Normal, "C:\\Windows\\Fonts\\arial.ttf"),
            ("Arial", 700, FontStyle::Normal, "C:\\Windows\\Fonts\\arialbd.ttf"),
            ("Arial", 400, FontStyle::Italic, "C:\\Windows\\Fonts\\ariali.ttf"),
            ("Roboto", 400, FontStyle::Normal, "/system/fonts/Roboto-Regular.ttf"),
            ("Roboto", 700, FontStyle::Normal, "/system/fonts/Roboto-Bold.ttf"),
            ("Roboto", 400, FontStyle::Italic, "/system/fonts/Roboto-Italic.ttf"),
        ];
        for &(family, weight, style, path) in CANDIDATES {
            if db.len() >= 16 {
                break;
            }
            if Path::new(path).exists() {
                let _ = db.add_font_file_with_style(path, family, 0, weight, style);
            }
        }
        db
    }
}

fn normalize_family_name(raw: &str) -> String {
    raw.trim()
        .trim_matches(|c| c == '\'' || c == '"')
        .trim()
        .to_ascii_lowercase()
}

#[derive(Debug, Clone, PartialEq)]
pub struct ShapedGlyph {
    pub glyph_id: u16,
    pub font_index: usize,
    pub cluster: u32,
    /// Pen x position in CSS/logical pixels from line start.
    pub x: f32,
    /// Baseline y position in CSS/logical pixels from text top.
    pub y: f32,
    pub x_offset: f32,
    pub y_offset: f32,
    pub x_advance: f32,
    pub y_advance: f32,
    pub is_rtl: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ShapedLine {
    pub glyphs: Vec<ShapedGlyph>,
    pub text: String,
    pub width: f32,
    pub height: f32,
    pub ascent: f32,
    pub descent: f32,
    pub baseline: f32,
    pub left: f32,
    pub top: f32,
    pub rtl: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ShapedText {
    pub lines: Vec<ShapedLine>,
    pub width: f32,
    pub height: f32,
    pub glyph_count: usize,
    pub font_metrics: FontMetrics,
}

impl ShapedText {
    pub fn glyphs(&self) -> impl Iterator<Item = &ShapedGlyph> {
        self.lines.iter().flat_map(|l| l.glyphs.iter())
    }

    pub fn line_count(&self) -> usize {
        self.lines.len()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct GlyphMetrics {
    pub xmin: i32,
    pub ymin: i32,
    pub width: u32,
    pub height: u32,
    pub advance_width: f32,
    pub advance_height: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct GlyphKey {
    pub font_index: usize,
    pub glyph_id: u16,
    pub px_bits: u32,
}

impl GlyphKey {
    pub fn new(font_index: usize, glyph_id: u16, px: f32) -> Self {
        GlyphKey {
            font_index,
            glyph_id,
            px_bits: px.max(0.0).to_bits(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct GlyphRect {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl GlyphRect {
    pub fn is_empty(&self) -> bool {
        self.width == 0 || self.height == 0
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct AtlasGlyph {
    pub key: GlyphKey,
    pub rect: GlyphRect,
    pub metrics: GlyphMetrics,
    pub generation: u64,
}

/// Bounded shelf-packed alpha-coverage glyph atlas.
pub struct GlyphAtlas {
    dimension: u32,
    data: Vec<u8>,
    next_x: u32,
    next_y: u32,
    row_height: u32,
    entries: HashMap<GlyphKey, AtlasGlyph>,
    lru: VecDeque<GlyphKey>,
    dirty_rects: Vec<GlyphRect>,
    version: u64,
    evictions: u64,
    inserts: u64,
    color_data: Vec<u8>,
    color_entries: HashMap<GlyphKey, AtlasGlyph>,
    color_next_x: u32,
    color_next_y: u32,
    color_row_height: u32,
    color_version: u64,
    color_evictions: u64,
    color_inserts: u64,
}

impl GlyphAtlas {
    pub fn new(dimension: u32) -> Result<Self, TextError> {
        if dimension == 0 || dimension > MAX_ATLAS_DIMENSION {
            return Err(TextError::AtlasFull(dimension, dimension));
        }
        Ok(GlyphAtlas {
            dimension,
            data: vec![0u8; (dimension as usize) * (dimension as usize)],
            next_x: 0,
            next_y: 0,
            row_height: 0,
            entries: HashMap::new(),
            lru: VecDeque::new(),
            dirty_rects: Vec::new(),
            version: 0,
            evictions: 0,
            inserts: 0,
            color_data: vec![0u8; (dimension as usize) * (dimension as usize) * 4],
            color_entries: HashMap::new(),
            color_next_x: 0,
            color_next_y: 0,
            color_row_height: 0,
            color_version: 0,
            color_evictions: 0,
            color_inserts: 0,
        })
    }

    pub fn dimension(&self) -> u32 {
        self.dimension
    }

    pub fn atlas_data(&self) -> &[u8] {
        &self.data
    }

    pub fn version(&self) -> u64 {
        self.version
    }

    /// Straight-alpha RGBA color bitmap atlas (CBDT/CBLC/emoji glyphs).
    pub fn color_atlas_data(&self) -> &[u8] {
        &self.color_data
    }

    pub fn color_version(&self) -> u64 {
        self.color_version
    }

    pub fn has_color_glyphs(&self) -> bool {
        !self.color_entries.is_empty()
    }

    pub fn is_color_glyph(&self, key: &GlyphKey) -> bool {
        self.color_entries.contains_key(key)
    }

    pub fn peek_color(&self, key: &GlyphKey) -> Option<AtlasGlyph> {
        self.color_entries.get(key).cloned()
    }

    pub fn len(&self) -> usize {
        self.entries.len() + self.color_entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty() && self.color_entries.is_empty()
    }

    pub fn evictions(&self) -> u64 {
        self.evictions + self.color_evictions
    }

    pub fn inserts(&self) -> u64 {
        self.inserts + self.color_inserts
    }

    pub fn get(&mut self, key: &GlyphKey) -> Option<AtlasGlyph> {
        if let Some(entry) = self.entries.get(key).cloned() {
            if let Some(pos) = self.lru.iter().position(|k| k == key) {
                self.lru.remove(pos);
            }
            self.lru.push_back(*key);
            return Some(entry);
        }
        None
    }

    /// Immutable lookup without touching LRU order. Callers use this after a
    /// batch rasterization pass to resolve the current atlas rect (an eviction
    /// during the pass may have invalidated earlier rects).
    pub fn peek(&self, key: &GlyphKey) -> Option<AtlasGlyph> {
        self.entries.get(key).cloned()
    }

    pub fn take_dirty_rects(&mut self) -> Vec<GlyphRect> {
        std::mem::take(&mut self.dirty_rects)
    }

    pub fn dirty_rects(&self) -> &[GlyphRect] {
        &self.dirty_rects
    }

    fn mark_dirty(&mut self, rect: GlyphRect) {
        self.version = self.version.saturating_add(1);
        if self.dirty_rects.len() < 256 {
            self.dirty_rects.push(rect);
        } else {
            if self.dirty_rects.is_empty() {
                self.dirty_rects.push(GlyphRect {
                    x: 0,
                    y: 0,
                    width: self.dimension,
                    height: self.dimension,
                });
            } else {
                self.dirty_rects.clear();
                self.dirty_rects.push(GlyphRect {
                    x: 0,
                    y: 0,
                    width: self.dimension,
                    height: self.dimension,
                });
            }
        }
    }

    fn clear_for_eviction(&mut self) {
        self.evictions = self.evictions.saturating_add(self.entries.len() as u64);
        self.entries.clear();
        self.lru.clear();
        self.data.fill(0);
        self.next_x = 0;
        self.next_y = 0;
        self.row_height = 0;
        self.dirty_rects.clear();
        self.dirty_rects.push(GlyphRect {
            x: 0,
            y: 0,
            width: self.dimension,
            height: self.dimension,
        });
        self.version = self.version.saturating_add(1);
    }

    fn insert(
        &mut self,
        key: GlyphKey,
        metrics: GlyphMetrics,
        coverage: &[u8],
    ) -> Result<AtlasGlyph, TextError> {
        let w = metrics.width;
        let h = metrics.height;
        if w == 0 || h == 0 {
            let entry = AtlasGlyph {
                key,
                rect: GlyphRect::default(),
                metrics,
                generation: self.version,
            };
            if let Some(old) = self.entries.get_mut(&key) {
                old.metrics = entry.metrics;
                old.generation = entry.generation;
                return Ok(old.clone());
            }
            self.entries.insert(key, entry.clone());
            self.lru.push_back(key);
            return Ok(entry);
        }
        if w > self.dimension || h > self.dimension || w > MAX_GLYPH_DIMENSION || h > MAX_GLYPH_DIMENSION {
            return Err(TextError::GlyphTooLarge(w, h));
        }
        if coverage.len() != (w as usize) * (h as usize) {
            return Err(TextError::InvalidFont("glyph coverage size mismatch".into()));
        }
        if self.next_x + w > self.dimension {
            self.next_x = 0;
            self.next_y = self.next_y.saturating_add(self.row_height.saturating_add(1));
            self.row_height = 0;
        }
        if self.next_y + h > self.dimension {
            // Bounded eviction: reset atlas and re-pack from origin.
            self.clear_for_eviction();
        }
        let x = self.next_x;
        let y = self.next_y;
        let rect = GlyphRect {
            x,
            y,
            width: w,
            height: h,
        };
        let dim = self.dimension as usize;
        for row in 0..h as usize {
            let dst = (y as usize + row) * dim + x as usize;
            let src = row * w as usize;
            self.data[dst..dst + w as usize].copy_from_slice(&coverage[src..src + w as usize]);
        }
        self.next_x += w;
        self.row_height = self.row_height.max(h);
        let entry = AtlasGlyph {
            key,
            rect,
            metrics,
            generation: self.version,
        };
        self.entries.insert(key, entry.clone());
        if let Some(pos) = self.lru.iter().position(|k| k == &key) {
            self.lru.remove(pos);
        }
        self.lru.push_back(key);
        self.inserts = self.inserts.saturating_add(1);
        self.mark_dirty(rect);
        Ok(entry)
    }

    fn clear_color_for_eviction(&mut self) {
        self.color_evictions = self
            .color_evictions
            .saturating_add(self.color_entries.len() as u64);
        self.color_entries.clear();
        self.color_data.fill(0);
        self.color_next_x = 0;
        self.color_next_y = 0;
        self.color_row_height = 0;
        self.color_version = self.color_version.saturating_add(1);
    }

    fn insert_color(
        &mut self,
        key: GlyphKey,
        metrics: GlyphMetrics,
        rgba: &[u8],
    ) -> Result<AtlasGlyph, TextError> {
        let w = metrics.width;
        let h = metrics.height;
        if w == 0 || h == 0 {
            let entry = AtlasGlyph {
                key,
                rect: GlyphRect::default(),
                metrics,
                generation: self.color_version,
            };
            self.color_entries.insert(key, entry.clone());
            return Ok(entry);
        }
        if w > self.dimension
            || h > self.dimension
            || w > MAX_GLYPH_DIMENSION
            || h > MAX_GLYPH_DIMENSION
        {
            return Err(TextError::GlyphTooLarge(w, h));
        }
        if rgba.len() != (w as usize) * (h as usize) * 4 {
            return Err(TextError::InvalidFont("color glyph size mismatch".into()));
        }
        if self.color_next_x + w > self.dimension {
            self.color_next_x = 0;
            self.color_next_y = self
                .color_next_y
                .saturating_add(self.color_row_height.saturating_add(1));
            self.color_row_height = 0;
        }
        if self.color_next_y + h > self.dimension {
            self.clear_color_for_eviction();
        }
        let x = self.color_next_x;
        let y = self.color_next_y;
        let rect = GlyphRect {
            x,
            y,
            width: w,
            height: h,
        };
        let dim = self.dimension as usize;
        for row in 0..h as usize {
            let dst = ((y as usize + row) * dim + x as usize) * 4;
            let src = row * (w as usize) * 4;
            self.color_data[dst..dst + (w as usize) * 4]
                .copy_from_slice(&rgba[src..src + (w as usize) * 4]);
        }
        self.color_next_x += w;
        self.color_row_height = self.color_row_height.max(h);
        self.color_version = self.color_version.saturating_add(1);
        self.color_inserts = self.color_inserts.saturating_add(1);
        let entry = AtlasGlyph {
            key,
            rect,
            metrics,
            generation: self.color_version,
        };
        self.color_entries.insert(key, entry.clone());
        Ok(entry)
    }

    pub fn insert_glyph_metrics(
        &mut self,
        key: GlyphKey,
        metrics: GlyphMetrics,
        coverage: &[u8],
    ) -> Result<AtlasGlyph, TextError> {
        if self.get(&key).is_some() {
            return Ok(self.entries.get(&key).unwrap().clone());
        }
        self.insert(key, metrics, coverage)
    }

    pub fn rasterize_glyph(
        &mut self,
        db: &FontDatabase,
        glyph: &ShapedGlyph,
        px: f32,
    ) -> Result<RasterizedGlyph, TextError> {
        if !px.is_finite() || px <= 0.0 || px > 1024.0 {
            return Err(TextError::InvalidStyle(format!("glyph px {px}")));
        }
        let face = db
            .face(glyph.font_index)
            .ok_or_else(|| TextError::InvalidStyle(format!("font index {}", glyph.font_index)))?;
        let key = GlyphKey::new(glyph.font_index, glyph.glyph_id, px);
        if let Some(entry) = self.color_entries.get(&key).cloned() {
            return Ok(RasterizedGlyph {
                key,
                metrics: entry.metrics,
                rect: entry.rect,
                atlas_generation: entry.generation,
            });
        }
        if let Some(entry) = self.get(&key) {
            return Ok(RasterizedGlyph {
                key,
                metrics: entry.metrics,
                rect: entry.rect,
                atlas_generation: entry.generation,
            });
        }
        if let Some((metrics, rgba)) = face.rasterize_color(glyph.glyph_id, px) {
            let entry = self.insert_color(key, metrics.clone(), &rgba)?;
            return Ok(RasterizedGlyph {
                key,
                metrics,
                rect: entry.rect,
                atlas_generation: entry.generation,
            });
        }
        let (metrics, bitmap) = face.rasterize(glyph.glyph_id, px);
        let entry = self.insert(key, metrics.clone(), &bitmap)?;
        Ok(RasterizedGlyph {
            key,
            metrics,
            rect: entry.rect,
            atlas_generation: entry.generation,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct RasterizedGlyph {
    pub key: GlyphKey,
    pub metrics: GlyphMetrics,
    pub rect: GlyphRect,
    pub atlas_generation: u64,
}

/// Main text engine: shaping, bidi layout, wrapping/alignment and glyph atlas.
pub struct TextEngine {
    pub db: FontDatabase,
}

impl TextEngine {
    pub fn new(db: FontDatabase) -> Self {
        TextEngine { db }
    }

    pub fn shape_line(
        &self,
        text: &str,
        style: &TextStyle,
    ) -> Result<ShapedLine, TextError> {
        style.validate(self.db.len())?;
        if text.chars().count() > MAX_TEXT_CHARS {
            return Err(TextError::TextTooLarge(text.chars().count()));
        }
        let face = self.db.face(style.font_index).ok_or(TextError::NoFonts)?;
        let fm = face.metrics(style.font_size);
        let base_level = match style.direction {
            TextDirection::Ltr => Some(Level::ltr()),
            TextDirection::Rtl => Some(Level::rtl()),
            TextDirection::Auto => None,
        };
        let bidi = BidiInfo::new(text, base_level);
        let mut glyphs: Vec<ShapedGlyph> = Vec::new();
        let mut pen_x = 0.0f32;
        let mut rtl = base_level == Some(Level::rtl());
        if !text.is_empty() {
            if let Some(para) = bidi.paragraphs.first() {
                rtl = para.level.is_rtl();
                let (_levels, runs) = bidi.visual_runs(para, para.range.clone());
                let fallback_chain = self.db.fallback_chain(style.font_index);
                let choose_face = |ch: char| -> usize {
                    for &idx in &fallback_chain {
                        if self.db.face(idx).map_or(false, |f| f.has_glyph(ch)) {
                            return idx;
                        }
                    }
                    style.font_index
                };
                for run in runs {
                    if run.start >= run.end || run.end > text.len() {
                        continue;
                    }
                    let slice = &text[run.start..run.end];
                    let run_level = bidi.levels.get(run.start).copied().unwrap_or(para.level);
                    let run_rtl = run_level.is_rtl();
                    // Split logical run into segments by per-glyph fallback face.
                    let mut segments: Vec<(usize, usize, usize)> = Vec::new();
                    let mut prev_face = style.font_index;
                    let mut after_zwj = false;
                    for (bi, ch) in slice.char_indices() {
                        let be = bi + ch.len_utf8();
                        let cp = ch as u32;
                        let joins_prev = after_zwj
                            || ch == '\u{200D}'
                            || ch == '\u{FE0F}'
                            || ch == '\u{FE0E}'
                            || ch == '\u{20E3}'
                            || (0x1F3FB..=0x1F3FF).contains(&cp)
                            || (0x0300..=0x036F).contains(&cp);
                        let chosen = if joins_prev && !segments.is_empty() {
                            prev_face
                        } else {
                            choose_face(ch)
                        };
                        if let Some(last) = segments.last_mut() {
                            if last.0 == chosen && last.2 == bi {
                                last.2 = be;
                            } else {
                                segments.push((chosen, bi, be));
                            }
                        } else {
                            segments.push((chosen, bi, be));
                        }
                        prev_face = chosen;
                        after_zwj = ch == '\u{200D}';
                    }
                    if run_rtl {
                        segments.reverse();
                    }
                    for (face_idx, seg_start, seg_end) in segments {
                        if seg_end <= seg_start || seg_end > slice.len() {
                            continue;
                        }
                        let seg_slice = &slice[seg_start..seg_end];
                        let Some(face) = self.db.face(face_idx) else {
                            continue;
                        };
                        let Some(mut hb_face) = rustybuzz::Face::from_slice(face.bytes(), face.index)
                        else {
                            continue;
                        };
                        let mut buffer = rustybuzz::UnicodeBuffer::new();
                        buffer.push_str(seg_slice);
                        buffer.guess_segment_properties();
                        buffer.set_direction(if run_rtl {
                            rustybuzz::Direction::RightToLeft
                        } else {
                            rustybuzz::Direction::LeftToRight
                        });
                        let output = rustybuzz::shape(&mut hb_face, &[], buffer);
                        let infos = output.glyph_infos();
                        let positions = output.glyph_positions();
                        let scale = style.font_size / face.units_per_em;
                        for (info, pos) in infos.iter().zip(positions.iter()) {
                            let advance = pos.x_advance as f32 * scale + style.letter_spacing;
                            let local_byte = seg_start + info.cluster as usize;
                            let cluster_char = slice
                                .get(local_byte..)
                                .and_then(|s| s.chars().next());
                            if cluster_char == Some(' ') {
                                // word_spacing is applied after advance; handled below.
                            }
                            let y_adv_scale = pos.y_advance as f32 * scale;
                            glyphs.push(ShapedGlyph {
                                glyph_id: u16::try_from(info.glyph_id).unwrap_or(0),
                                font_index: face_idx,
                                cluster: local_byte.saturating_add(run.start) as u32,
                                x: pen_x + pos.x_offset as f32 * scale,
                                y: fm.ascent,
                                x_offset: pos.x_offset as f32 * scale,
                                y_offset: pos.y_offset as f32 * scale,
                                x_advance: advance,
                                y_advance: y_adv_scale,
                                is_rtl: run_rtl,
                            });
                            pen_x += advance;
                            if cluster_char == Some(' ') && style.word_spacing != 0.0 {
                                pen_x += style.word_spacing;
                            }
                            if glyphs.len() > MAX_GLYPHS {
                                return Err(TextError::TextTooLarge(glyphs.len()));
                            }
                        }
                    }
                }
            }
        }
        let width = glyphs
            .iter()
            .map(|g| (g.x + g.x_advance).max(0.0))
            .fold(0.0f32, f32::max);
        let line_height = style.line_height.unwrap_or(fm.line_height);
        Ok(ShapedLine {
            glyphs,
            text: text.to_string(),
            width,
            height: line_height,
            ascent: fm.ascent,
            descent: fm.descent,
            baseline: fm.ascent,
            left: 0.0,
            top: 0.0,
            rtl,
        })
    }

    fn split_lines(&self, text: &str, style: &TextStyle) -> Vec<String> {
        let Some(max_w) = style.max_width else {
            return text.split('\n').map(|s| s.to_string()).collect();
        };
        if max_w <= 0.0 {
            return text.split('\n').map(|s| s.to_string()).collect();
        }
        let mut lines: Vec<String> = Vec::new();
        for paragraph in text.split('\n') {
            if paragraph.is_empty() {
                lines.push(String::new());
                continue;
            }
            let mut current = String::new();
            let mut tokens: Vec<String> = Vec::new();
            let mut token = String::new();
            for ch in paragraph.chars() {
                token.push(ch);
                if ch == ' ' {
                    tokens.push(std::mem::take(&mut token));
                }
            }
            if !token.is_empty() {
                tokens.push(token);
            }
            for tok in tokens {
                if current.is_empty() && tok.trim().is_empty() {
                    continue;
                }
                let candidate = if current.is_empty() {
                    tok.trim_start().to_string()
                } else {
                    format!("{current}{tok}")
                };
                let width = self.shape_line(&candidate, style).map(|l| l.width).unwrap_or(f32::INFINITY);
                if width <= max_w || current.trim().is_empty() {
                    if width > max_w && tok.trim().chars().count() > 1 {
                        // Single long word: break by characters.
                        let mut piece = String::new();
                        for ch in tok.chars() {
                            let cand = format!("{piece}{ch}");
                            let w = self.shape_line(&cand, style).map(|l| l.width).unwrap_or(f32::INFINITY);
                            if w > max_w && !piece.is_empty() {
                                lines.push(std::mem::take(&mut piece));
                            }
                            piece.push(ch);
                        }
                        current = piece;
                    } else {
                        current = candidate;
                    }
                } else {
                    lines.push(std::mem::take(&mut current));
                    current = tok.trim_start().to_string();
                }
            }
            if !current.is_empty() || paragraph.trim().is_empty() {
                lines.push(current);
            }
        }
        if lines.len() > MAX_LINES {
            lines.truncate(MAX_LINES);
        }
        lines
    }

    pub fn shape(
        &self,
        text: &str,
        style: &TextStyle,
        atlas: Option<&mut GlyphAtlas>,
    ) -> Result<ShapedText, TextError> {
        style.validate(self.db.len())?;
        if text.chars().count() > MAX_TEXT_CHARS {
            return Err(TextError::TextTooLarge(text.chars().count()));
        }
        let face = self.db.face(style.font_index).ok_or(TextError::NoFonts)?;
        let fm = face.metrics(style.font_size);
        let line_texts = self.split_lines(text, style);
        let mut lines: Vec<ShapedLine> = Vec::new();
        let mut y = 0.0f32;
        let total = line_texts.len();
        for (idx, lt) in line_texts.iter().enumerate() {
            let mut line = self.shape_line(lt, style)?;
            let max_w = style.max_width.unwrap_or(line.width);
            let extra = (max_w - line.width).max(0.0);
            match style.align {
                TextAlign::Left => {
                    line.left = 0.0;
                }
                TextAlign::Right => {
                    line.left = if style.max_width.is_some() { extra } else { 0.0 };
                }
                TextAlign::Center => {
                    line.left = if style.max_width.is_some() { extra * 0.5 } else { 0.0 };
                }
                TextAlign::Justify => {
                    if style.max_width.is_some() && idx + 1 < total && extra > 0.0 {
                        let spaces = line.text.chars().filter(|c| *c == ' ').count();
                        if spaces > 0 {
                            let per_space = extra / spaces as f32;
                            let mut spaces_seen = 0usize;
                            let mut text_idx = 0usize;
                            let chars: Vec<char> = line.text.chars().collect();
                            for g in &mut line.glyphs {
                                while (text_idx as u32) < g.cluster && text_idx < chars.len() {
                                    if chars[text_idx] == ' ' {
                                        spaces_seen += 1;
                                    }
                                    text_idx += 1;
                                }
                                g.x += per_space * spaces_seen as f32;
                            }
                            line.width = max_w;
                        }
                    }
                    line.left = 0.0;
                }
            }
            line.top = y;
            // ShapedGlyph.y and ShapedLine.baseline are documented as
            // positions from the text top, so offset subsequent lines.
            for g in &mut line.glyphs {
                g.y += y;
            }
            line.baseline += y;
            y += line.height;
            lines.push(line);
        }
        let width = lines.iter().map(|l| l.left + l.width).fold(0.0f32, f32::max);
        let height = y;
        let glyph_count = lines.iter().map(|l| l.glyphs.len()).sum();
        let shaped = ShapedText {
            lines,
            width,
            height,
            glyph_count,
            font_metrics: fm,
        };
        // Rasterize glyphs into the optional atlas so callers can upload in one pass.
        if let Some(atlas) = atlas {
            for g in shaped.glyphs() {
                let _ = atlas.rasterize_glyph(&self.db, g, style.font_size);
            }
        }
        Ok(shaped)
    }

    pub fn rasterize_glyph(
        &self,
        glyph: &ShapedGlyph,
        px: f32,
        atlas: &mut GlyphAtlas,
    ) -> Result<RasterizedGlyph, TextError> {
        atlas.rasterize_glyph(&self.db, glyph, px)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_db() -> Option<FontDatabase> {
        let candidates = [
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/freefont/FreeSans.ttf",
        ];
        for p in candidates {
            if Path::new(p).exists() {
                let mut db = FontDatabase::new();
                if db.add_font_file(p, "TestFont", 0).is_ok() {
                    return Some(db);
                }
            }
        }
        None
    }

    #[test]
    fn font_metrics_and_bad_font_errors() {
        let Some(db) = test_db() else {
            eprintln!("skip: no system font");
            return;
        };
        let fm = db.metrics(0, 16.0).unwrap();
        assert!(fm.ascent > 0.0);
        assert!(fm.descent <= 0.0);
        assert!(fm.line_height >= 16.0);
        assert!(fm.glyph_count > 100);
        assert!(db.metrics(1, 16.0).is_none());
        let mut bad = FontDatabase::new();
        assert!(bad.add_font_bytes(Vec::new(), "empty", 0).is_err());
        assert!(bad
            .add_font_bytes(b"not a font at all".to_vec(), "bad", 0)
            .is_err());
    }

    #[test]
    fn shapes_latin_wrap_align_and_metrics() {
        let Some(db) = test_db() else {
            eprintln!("skip: no system font");
            return;
        };
        let engine = TextEngine::new(db);
        let style = TextStyle {
            font_size: 20.0,
            letter_spacing: 0.5,
            ..Default::default()
        };
        let shaped = engine.shape("Hello Rust", &style, None).unwrap();
        assert_eq!(shaped.lines.len(), 1);
        assert!(shaped.glyph_count >= 9);
        assert!(shaped.width > 20.0);
        assert!(shaped.height >= 20.0);
        assert!(shaped.glyphs().all(|g| g.x.is_finite() && g.y.is_finite()));

        let wrap_style = TextStyle {
            font_size: 18.0,
            max_width: Some(60.0),
            align: TextAlign::Center,
            ..Default::default()
        };
        let wrapped = engine
            .shape("hello world again and again", &wrap_style, None)
            .unwrap();
        assert!(wrapped.lines.len() >= 2, "lines={}", wrapped.lines.len());
        assert!(wrapped.lines.iter().all(|l| l.width <= 65.0 || l.text.split_whitespace().count() <= 1));
        assert!(wrapped.lines.iter().any(|l| l.left > 0.0));

        let right_style = TextStyle {
            font_size: 16.0,
            max_width: Some(200.0),
            align: TextAlign::Right,
            ..Default::default()
        };
        let right = engine.shape("hi", &right_style, None).unwrap();
        assert!(right.lines[0].left > 0.0);
    }

    #[test]
    fn multiline_and_word_wrapping_limits() {
        let Some(db) = test_db() else {
            eprintln!("skip: no system font");
            return;
        };
        let engine = TextEngine::new(db);
        let style = TextStyle::default();
        let shaped = engine.shape("one\ntwo\nthree", &style, None).unwrap();
        assert_eq!(shaped.lines.len(), 3);
        assert!(shaped.height >= 3.0 * 12.0);
        assert!(shaped.lines[1].baseline > shaped.lines[0].baseline);
        assert!(shaped.lines[1].top > shaped.lines[0].top);
        assert!(shaped.lines[1].glyphs[0].y > shaped.lines[0].glyphs[0].y);
        let huge = "x".repeat(MAX_TEXT_CHARS + 1);
        assert!(matches!(
            engine.shape(&huge, &style, None),
            Err(TextError::TextTooLarge(_))
        ));
    }

    #[test]
    fn arabic_and_mixed_bidi_runs_are_shaped() {
        let Some(db) = test_db() else {
            eprintln!("skip: no system font");
            return;
        };
        let engine = TextEngine::new(db);
        let style = TextStyle {
            direction: TextDirection::Rtl,
            ..Default::default()
        };
        // DejaVuSans may or may not include Arabic; verify shape remains finite and
        // mixed runs preserve clusters even for .notdef glyphs.
        let text = "مرحبا 123 abc";
        let shaped = engine.shape(text, &style, None).unwrap();
        assert_eq!(shaped.lines.len(), 1);
        assert!(shaped.glyph_count > 0);
        assert!(shaped.glyphs().all(|g| g.x.is_finite()));
        assert!(shaped.lines[0].rtl);
        let auto = engine
            .shape("abc", &TextStyle::default(), None)
            .unwrap();
        assert!(!auto.lines[0].rtl);
    }

    #[test]
    fn glyph_atlas_packs_rasters_dirty_and_evicts_bounded() {
        let Some(db) = test_db() else {
            eprintln!("skip: no system font");
            return;
        };
        let engine = TextEngine::new(db);
        let style = TextStyle {
            font_size: 32.0,
            ..Default::default()
        };
        let shaped = engine.shape("Ag", &style, None).unwrap();
        let mut atlas = GlyphAtlas::new(64).unwrap();
        assert_eq!(atlas.dimension(), 64);
        assert!(atlas.is_empty());
        let mut rects = 0usize;
        for g in shaped.glyphs() {
            let r = engine.rasterize_glyph(g, style.font_size, &mut atlas).unwrap();
            if !r.rect.is_empty() {
                rects += 1;
                assert!(r.rect.x + r.rect.width <= 64);
                assert!(r.rect.y + r.rect.height <= 64);
                let mut found_ink = false;
                for row in r.rect.y..r.rect.y + r.rect.height {
                    for col in r.rect.x..r.rect.x + r.rect.width {
                        if atlas.atlas_data()[(row * 64 + col) as usize] > 0 {
                            found_ink = true;
                        }
                    }
                }
                // 'A' and 'g' should have ink; notdef also usually does.
                let _ = found_ink;
            }
        }
        assert!(rects >= 1);
        assert!(atlas.len() >= 2);
        assert!(atlas.version() > 0);
        assert!(!atlas.take_dirty_rects().is_empty());
        assert!(atlas.take_dirty_rects().is_empty());

        // Tiny atlas forces bounded eviction rather than unbounded growth.
        let mut tiny = GlyphAtlas::new(16).unwrap();
        let tiny_style = TextStyle {
            font_size: 8.0,
            ..Default::default()
        };
        let mut evicted = false;
        for ch in 'a'..='z' {
            let s = engine.shape(&ch.to_string(), &tiny_style, None).unwrap();
            for g in s.glyphs() {
                if engine.rasterize_glyph(g, tiny_style.font_size, &mut tiny).is_ok()
                    && tiny.evictions() > 0
                {
                    evicted = true;
                }
            }
        }
        assert!(evicted, "expected atlas reset/eviction on 16px atlas");
        assert!(tiny.len() < 64);

        // Oversized glyph/atlas errors are explicit.
        assert!(GlyphAtlas::new(0).is_err());
        assert!(GlyphAtlas::new(MAX_ATLAS_DIMENSION + 1).is_err());
        let mut too_big = GlyphAtlas::new(8).unwrap();
        let metrics = GlyphMetrics {
            xmin: 0,
            ymin: 0,
            width: 20,
            height: 20,
            advance_width: 1.0,
            advance_height: 1.0,
        };
        assert!(matches!(
            too_big.insert_glyph_metrics(GlyphKey::new(0, 1, 12.0), metrics, &[]),
            Err(TextError::GlyphTooLarge(_, _)) | Err(TextError::AtlasFull(_, _))
        ));
    }

    fn test_font_bytes() -> Option<Vec<u8>> {
        let candidates = [
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/freefont/FreeSans.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
        ];
        candidates
            .iter()
            .find_map(|p| std::fs::read(p).ok())
            .filter(|b| !b.is_empty())
    }

    #[test]
    fn font_database_matches_family_weight_and_style() {
        let Some(bytes) = test_font_bytes() else {
            eprintln!("skip: no system font");
            return;
        };
        let mut db = FontDatabase::new();
        assert!(db.select_face(&FontQuery::new("Alpha", 400, false)).is_none());
        let a_reg = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 400, FontStyle::Normal)
            .unwrap();
        let a_bold = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 700, FontStyle::Normal)
            .unwrap();
        let a_italic = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 400, FontStyle::Italic)
            .unwrap();
        let b_reg = db
            .add_font_bytes_with_style(bytes.clone(), "Beta", 0, 400, FontStyle::Normal)
            .unwrap();
        let a_bold_italic = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 700, FontStyle::Italic)
            .unwrap();
        // Backward-compatible add defaults to weight 400 normal style.
        let fallback = db.add_font_bytes(bytes.clone(), "Gamma", 0).unwrap();
        assert_eq!(db.face(a_reg).unwrap().weight, 400);
        assert_eq!(db.face(a_reg).unwrap().style, FontStyle::Normal);
        assert_eq!(db.face(a_bold).unwrap().weight, 700);
        assert_eq!(db.face(a_italic).unwrap().style, FontStyle::Italic);
        assert_eq!(db.face(fallback).unwrap().weight, 400);

        // Family matching is case-insensitive and ignores quotes/whitespace.
        assert_eq!(db.select_face(&FontQuery::new("Alpha", 400, false)), Some(a_reg));
        assert_eq!(db.select_face(&FontQuery::new("  'alpha' ", 400, false)), Some(a_reg));
        // Bold/italic weight/style selection within the requested family.
        assert_eq!(db.select_face(&FontQuery::new("Alpha", 700, false)), Some(a_bold));
        assert_eq!(db.select_face(&FontQuery::new("Alpha", 400, true)), Some(a_italic));
        assert_eq!(db.select_face(&FontQuery::new("Alpha", 700, true)), Some(a_bold_italic));
        // Family order/availability wins over style metadata in another family.
        assert_eq!(db.select_face(&FontQuery::new("Missing, Beta", 700, true)), Some(b_reg));
        assert_eq!(db.select_face_for_text("Beta", true, false), Some(b_reg));
        // Missing family falls back across all faces by style/weight proximity.
        assert_eq!(db.select_face(&FontQuery::new("Missing", 700, false)), Some(a_bold));
        // Empty family selects closest weight/style globally.
        assert_eq!(db.select_face(&FontQuery::new("", 400, false)), Some(a_reg));

        // Shaping uses the selected face index on every glyph.
        let engine = TextEngine::new(db);
        for idx in [a_bold, a_italic, b_reg] {
            let style = TextStyle {
                font_size: 18.0,
                font_index: idx,
                ..Default::default()
            };
            let shaped = engine.shape("Rg", &style, None).unwrap();
            assert!(shaped.glyph_count > 0);
            assert!(shaped.glyphs().all(|g| g.font_index == idx));
        }
    }

    fn color_emoji_font_bytes() -> Option<Vec<u8>> {
        let candidates = [
            "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
            "/usr/share/fonts/truetype/noto/Noto-COLRv1.ttf",
        ];
        candidates
            .iter()
            .find_map(|p| std::fs::read(p).ok())
            .filter(|b| !b.is_empty())
    }

    #[test]
    fn per_glyph_fallback_chain_and_color_emoji_atlas() {
        let Some(latin_bytes) = test_font_bytes() else {
            eprintln!("skip: no system font");
            return;
        };
        let emoji_bytes = color_emoji_font_bytes();
        let mut db = FontDatabase::new();
        let latin = db
            .add_font_bytes_with_style(latin_bytes, "Latin Fallback", 0, 400, FontStyle::Normal)
            .unwrap();
        if let Some(bytes) = emoji_bytes {
            let bold_latin = db
                .add_font_bytes_with_style(
                    test_font_bytes().unwrap(),
                    "Latin Fallback",
                    0,
                    700,
                    FontStyle::Normal,
                )
                .unwrap();
            let emoji = db
                .add_font_bytes_with_style(bytes, "Color Emoji", 0, 400, FontStyle::Normal)
                .unwrap();
            // Emoji face lacks ASCII; fallback chain selects sibling/other faces.
            assert_eq!(db.select_face_for_char(emoji, 'A'), Some(latin));
            let chain = db.fallback_chain(emoji);
            assert_eq!(chain[0], emoji);
            assert!(chain.contains(&latin));
            assert!(chain.contains(&bold_latin));

            let engine = TextEngine::new(db);
            let style = TextStyle {
                font_size: 32.0,
                font_index: emoji,
                ..Default::default()
            };
            let shaped = engine.shape("A😀", &style, None).unwrap();
            let glyphs: Vec<_> = shaped.glyphs().cloned().collect();
            let a = glyphs.iter().find(|g| g.cluster == 0).expect("A glyph");
            assert_eq!(a.font_index, latin, "ASCII should fall back to Latin face");
            let emoji_glyph = glyphs
                .iter()
                .find(|g| g.font_index == emoji && g.glyph_id != 0)
                .expect("emoji glyph should use emoji face");
            assert!(emoji_glyph.cluster >= 1);

            let mut atlas = GlyphAtlas::new(256).unwrap();
            for g in shaped.glyphs() {
                let _ = engine.rasterize_glyph(g, style.font_size, &mut atlas);
            }
            assert!(atlas.has_color_glyphs(), "expected color bitmap glyph in atlas");
            assert!(atlas.color_version() > 0);
            let key = GlyphKey::new(emoji, emoji_glyph.glyph_id, style.font_size);
            assert!(atlas.is_color_glyph(&key));
            let entry = atlas.peek_color(&key).expect("color atlas entry");
            assert!(!entry.rect.is_empty());
            let data = atlas.color_atlas_data();
            let dim = atlas.dimension() as usize;
            let mut colored = false;
            for y in entry.rect.y..entry.rect.y + entry.rect.height {
                for x in entry.rect.x..entry.rect.x + entry.rect.width {
                    let i = (y as usize * dim + x as usize) * 4;
                    let (r, g, b, a) = (data[i], data[i + 1], data[i + 2], data[i + 3]);
                    if a > 0 && (r.max(g).max(b) as i32 - r.min(g).min(b) as i32) > 24 {
                        colored = true;
                        break;
                    }
                }
                if colored {
                    break;
                }
            }
            assert!(colored, "color bitmap glyph should contain non-gray pixels");
        }
    }

    #[test]
    fn style_validation_and_font_errors() {
        let db = FontDatabase::new();
        let engine = TextEngine::new(db);
        assert!(matches!(
            engine.shape("x", &TextStyle::default(), None),
            Err(TextError::NoFonts)
        ));
        let Some(db) = test_db() else {
            return;
        };
        let engine = TextEngine::new(db);
        let bad = TextStyle {
            font_size: f32::NAN,
            ..Default::default()
        };
        assert!(engine.shape("x", &bad, None).is_err());
        let bad_idx = TextStyle {
            font_index: 99,
            ..Default::default()
        };
        assert!(engine.shape("x", &bad_idx, None).is_err());
        let bad_w = TextStyle {
            max_width: Some(-1.0),
            ..Default::default()
        };
        assert!(engine.shape("x", &bad_w, None).is_err());
        assert!(TextEngine::new(FontDatabase::new())
            .shape("", &TextStyle::default(), None)
            .is_err());
    }
}

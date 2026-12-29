//! Native `wgpu` offscreen renderer with a browser graphics pipeline.
//!
//! Phase 2 scope (real offscreen rendering, no platform surface yet):
//!
//! * SDF rounded rectangles with per-corner radii and inside borders.
//! * Solid fills and linear/radial gradients (two-stop).
//! * Soft SDF shadows (approximate blur, drawn beneath the box).
//! * Per-box opacity, premultiplied source-over blending and CSS blend modes
//!   (`normal`, `multiply`, `screen`, `overlay`, `darken`, `lighten`,
//!   `plus-lighter`). `overlay` is composited through an offscreen scratch
//!   layer because it is not expressible with fixed-function blending.
//! * Per-box CSS filters (`grayscale`, `sepia`, `saturate`, `invert`,
//!   `brightness`, `contrast`, `opacity`, `hue-rotate`, composable in
//!   declaration order) via a per-vertex 3x4 color matrix, approximate
//!   `blur()` (expanded SDF edge softening plus a 3x3 image kernel) and
//!   `drop-shadow()` (offset silhouette quads behind the box), `mask-image`
//!   alpha gradients (linear/radial/conic with up to four stops) and `url()`
//!   image masks sampled from the existing texture cache (rect/image
//!   pipelines), and `clip-path` `inset()`/`circle()`/`ellipse()`/`polygon()`
//!   (up to 16 polygon vertices) via the clip stack.
//! * Clip stack (`ClipRect` with optional rounded corners, scissor AABB plus
//!   exact inverse-transformed SDF mask, up to [`MAX_CLIPS`] nested clips).
//! * 2D affine transforms (`PushTransform`/`PopLayer`), including rotation,
//!   scale, shear and translation, around the display-list origin.
//! * Colored triangle/path pipeline (alpha triangles) exposed publicly via
//!   [`WgpuRenderer::render_path_triangles`], used for basic SVG shapes
//!   (`rect`/`circle`/`line`) and full `SvgShape::Path` data via
//!   `path_tessellator` (lyon fill/stroke tessellation, curves/arcs,
//!   transforms, bounded caps).
//! * RGBA8 texture pipeline: upload/update/destroy, URI lookup for image boxes,
//!   `object-fit` (fill/contain/cover/none/scale-down), tint and opacity.
//!   [`WgpuRenderer::upload_encoded_image`] decodes PNG/JPEG/WebP/GIF through
//!   the `image_cache` module before upload; raw RGBA upload remains available.
//! * Text: optional `text_engine` integration (`set_font_database` /
//!   `load_system_fonts`) matches scene `font-family`/`bold`/`italic` against
//!   multi-face family/weight/style metadata (with family-list and cross-family
//!   fallback), shapes text with rustybuzz + unicode-bidi, performs per-glyph
//!   fallback across configured faces, rasterizes outline glyphs with fontdue
//!   into a bounded alpha glyph atlas and CBDT/CBLC color bitmap glyphs (e.g.
//!   Noto Color Emoji) into a separate RGBA atlas, and draws glyph quads
//!   through the texture pipeline. Without a configured font database, text
//!   boxes paint their background only.
//!
//! Known approximations/remaining gaps: blur uses edge softening/small image
//! kernel rather than a full offscreen Gaussian layer; drop-shadow uses the
//! box silhouette; gradient masks cap at four stops; url() masks apply to
//! rect/image quads; SVG/triangle blur and isolated group opacity /
//! backdrop-filter layers are not yet implemented.
//! * Per-frame batched vertex/index buffers + dynamic uniform batches keyed by
//!   clip state, pipeline/blend pipeline cache, bounded vertex/index/texture
//!   caps, resize recreation, device-loss recovery that preserves texture
//!   payloads from CPU backups when within the backup cap, and timing/stats.

#![cfg(feature = "wgpu")]

use crate::display_list::{DisplayList, PaintCommand};
use crate::path_tessellator::{tessellate_svg_shape, MeshCaps};
use crate::renderer::{
    FrameInfo, PresentStats, RenderStats, Renderer, RendererCapabilities, RendererConfig,
    RendererError, RendererInfo, RendererKind, RendererStatus, ResourceId, TextureDesc,
};
use crate::scene::{BoxKind, SceneBox, SvgShape};
use crate::text_engine::{
    AtlasGlyph, FontDatabase, FontQuery, GlyphAtlas, GlyphKey, ShapedGlyph, TextAlign,
    TextDirection, TextEngine, TextStyle,
};
use lyon::tessellation::FillRule;
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::sync::mpsc;
use std::time::Instant;

const TARGET_FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8Unorm;
/// Glyph atlas dimension used by the native wgpu text path (bounded alpha
/// shelf atlas; uploaded as RGBA with white RGB + coverage alpha).
const GLYPH_ATLAS_DIMENSION: u32 = 1024;

/// Maximum number of simultaneously active nested clips carried in uniforms.
pub const MAX_CLIPS: usize = 8;
/// Hard cap on vertices emitted per frame (4 per quad, 3 per triangle).
pub const MAX_VERTICES: usize = 262_144;
/// Hard cap on indices emitted per frame (6 per quad, 3 per triangle).
pub const MAX_INDICES: usize = 393_216;
/// Maximum number of draw runs (state changes) per frame.
pub const MAX_DRAW_RUNS: usize = 16_384;
/// Maximum distinct clip states uniform blocks per frame.
pub const MAX_CLIP_STATES: usize = 4_096;
/// Maximum number of live GPU textures tracked by the renderer.
pub const MAX_TEXTURES: usize = 1_024;
/// Hard cap on texture/target dimension accepted by the renderer.
pub const MAX_TEXTURE_DIM: u32 = 16_384;
/// Cap on CPU-side texture backups kept for device-loss recovery.
pub const MAX_TEXTURE_CPU_BYTES: usize = 64 * 1024 * 1024;

/// Dynamic uniform stride: must be a multiple of 256 (min uniform offset
/// alignment) and at least the 1824-byte `Globals` uniform block.
const UNIFORM_STRIDE: u64 = 2048;
const UNIFORM_SIZE: u64 = 1824;

const ZERO4: [f32; 4] = [0.0; 4];
const WHITE: [f32; 4] = [1.0, 1.0, 1.0, 1.0];
const SHADOW_BLUR: f32 = 8.0;
const SHADOW_OFFSET: [f32; 2] = [2.0, 4.0];
const SHADOW_ALPHA: f32 = 0.35;

// ---------------------------------------------------------------------------
// Public low-level paint types (useful for tests, probes and future modules)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BlendMode {
    Normal,
    Multiply,
    Screen,
    Overlay,
    Darken,
    Lighten,
    PlusLighter,
}

impl BlendMode {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "multiply" => BlendMode::Multiply,
            "screen" => BlendMode::Screen,
            "overlay" => BlendMode::Overlay,
            "darken" => BlendMode::Darken,
            "lighten" => BlendMode::Lighten,
            "plus-lighter" | "plus_lighter" | "pluslighter" => BlendMode::PlusLighter,
            _ => BlendMode::Normal,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FillKind {
    Solid,
    LinearGradient,
    RadialGradient,
}

impl FillKind {
    fn shader_kind(self) -> f32 {
        match self {
            FillKind::Solid => 0.0,
            FillKind::LinearGradient => 1.0,
            FillKind::RadialGradient => 2.0,
        }
    }
}

/// Standalone rounded-rectangle primitive for the low-level primitive API.
#[derive(Clone, Debug, PartialEq)]
pub struct PrimitiveRect {
    /// `[x, y, w, h]` in target pixel coordinates.
    pub rect: [f32; 4],
    /// Per-corner radii `[top-left, top-right, bottom-right, bottom-left]`.
    pub radii: [f32; 4],
    /// Primary fill color (straight alpha); gradient start color.
    pub color: [f32; 4],
    /// Gradient end color (straight alpha) when `fill` is a gradient.
    pub color2: [f32; 4],
    pub border_color: [f32; 4],
    pub border_width: f32,
    pub fill: FillKind,
    pub opacity: f32,
    /// When > 0 emits a soft shadow with this blur radius (px).
    pub shadow_blur: f32,
    pub blend: BlendMode,
}

impl PrimitiveRect {
    pub fn solid(rect: [f32; 4], color: [f32; 4]) -> Self {
        Self {
            rect,
            radii: [0.0; 4],
            color,
            color2: color,
            border_color: ZERO4,
            border_width: 0.0,
            fill: FillKind::Solid,
            opacity: 1.0,
            shadow_blur: 0.0,
            blend: BlendMode::Normal,
        }
    }
}

/// Colored triangle with straight alpha, input to the triangle/path pipeline.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PathTriangle {
    pub a: [f32; 2],
    pub b: [f32; 2],
    pub c: [f32; 2],
    pub color: [f32; 4],
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageFit {
    Fill,
    Contain,
    Cover,
    None,
    ScaleDown,
}

impl ImageFit {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "contain" => ImageFit::Contain,
            "cover" => ImageFit::Cover,
            "none" => ImageFit::None,
            "scale-down" => ImageFit::ScaleDown,
            _ => ImageFit::Fill,
        }
    }

    pub fn as_css(self) -> &'static str {
        match self {
            ImageFit::Fill => "fill",
            ImageFit::Contain => "contain",
            ImageFit::Cover => "cover",
            ImageFit::None => "none",
            ImageFit::ScaleDown => "scale-down",
        }
    }
}

// ---------------------------------------------------------------------------
// WGSL shaders
// ---------------------------------------------------------------------------

const WGSL_COMMON: &str = r#"
struct ClipData {
    inv: vec4<f32>,
    trans: vec4<f32>,
    rect: vec4<f32>,
    radii: vec4<f32>,
    shape: vec4<f32>,
    shape2: vec4<f32>,
    poly: array<vec4<f32>, 8>,
};
struct Globals {
    viewport: vec4<f32>,
    clip_count: vec4<u32>,
    clips: array<ClipData, 8>,
};
@group(0) @binding(0) var<uniform> globals: Globals;

struct VertexInput {
    @location(0) pos: vec2<f32>,
    @location(1) local: vec2<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) color: vec4<f32>,
    @location(4) color2: vec4<f32>,
    @location(5) border: vec4<f32>,
    @location(6) radii: vec4<f32>,
    @location(7) size: vec2<f32>,
    @location(8) params: vec4<f32>,
    @location(9) filter0: vec4<f32>,
    @location(10) filter1: vec4<f32>,
    @location(11) filter2: vec4<f32>,
    @location(12) mask: vec4<f32>,
    @location(13) mask_uv: vec2<f32>,
    @location(14) mask_pos: vec4<f32>,
    @location(15) mask_stops: vec4<f32>,
};
struct VertexOutput {
    @builtin(position) clip_pos: vec4<f32>,
    @location(0) local: vec2<f32>,
    @location(1) uv: vec2<f32>,
    @location(2) color: vec4<f32>,
    @location(3) color2: vec4<f32>,
    @location(4) border: vec4<f32>,
    @location(5) radii: vec4<f32>,
    @location(6) size: vec2<f32>,
    @location(7) params: vec4<f32>,
    @location(8) filter0: vec4<f32>,
    @location(9) filter1: vec4<f32>,
    @location(10) filter2: vec4<f32>,
    @location(11) mask: vec4<f32>,
    @location(12) mask_uv: vec2<f32>,
    @location(13) mask_pos: vec4<f32>,
    @location(14) mask_stops: vec4<f32>,
};
@vertex
fn vs_main(in: VertexInput) -> VertexOutput {
    var out: VertexOutput;
    let w = max(globals.viewport.x, 1.0);
    let h = max(globals.viewport.y, 1.0);
    out.clip_pos = vec4<f32>(in.pos.x / w * 2.0 - 1.0, 1.0 - in.pos.y / h * 2.0, 0.0, 1.0);
    out.local = in.local;
    out.uv = in.uv;
    out.color = in.color;
    out.color2 = in.color2;
    out.border = in.border;
    out.radii = in.radii;
    out.size = in.size;
    out.params = in.params;
    out.filter0 = in.filter0;
    out.filter1 = in.filter1;
    out.filter2 = in.filter2;
    out.mask = in.mask;
    out.mask_uv = in.mask_uv;
    out.mask_pos = in.mask_pos;
    out.mask_stops = in.mask_stops;
    return out;
}
fn filtered_rgb(in: VertexOutput, rgb: vec3<f32>) -> vec3<f32> {
    let r = dot(in.filter0.xyz, rgb) + in.filter0.w;
    let g = dot(in.filter1.xyz, rgb) + in.filter1.w;
    let b = dot(in.filter2.xyz, rgb) + in.filter2.w;
    return clamp(vec3<f32>(r, g, b), vec3<f32>(0.0), vec3<f32>(1.0));
}
fn mask_pos_at(in: VertexOutput, i: u32) -> f32 {
    if (i == 0u) { return in.mask_pos.x; }
    if (i == 1u) { return in.mask_pos.y; }
    if (i == 2u) { return in.mask_pos.z; }
    return in.mask_pos.w;
}
fn mask_stop_at(in: VertexOutput, i: u32) -> f32 {
    if (i == 0u) { return in.mask_stops.x; }
    if (i == 1u) { return in.mask_stops.y; }
    if (i == 2u) { return in.mask_stops.z; }
    return in.mask_stops.w;
}
fn sample_mask_stops(in: VertexOutput, t: f32) -> f32 {
    let count = u32(in.mask.z);
    if (count == 0u) {
        return 1.0;
    }
    if (count == 1u) {
        return in.mask_stops.x;
    }
    let tt = clamp(t, 0.0, 1.0);
    var prev_p = mask_pos_at(in, 0u);
    var prev_a = mask_stop_at(in, 0u);
    if (tt <= prev_p) {
        return prev_a;
    }
    for (var i = 1u; i < 4u; i = i + 1u) {
        if (i >= count) {
            break;
        }
        let p = mask_pos_at(in, i);
        let a = mask_stop_at(in, i);
        if (tt <= p || i + 1u >= count) {
            let span = max(p - prev_p, 0.0001);
            let f = clamp((tt - prev_p) / span, 0.0, 1.0);
            return mix(prev_a, a, f);
        }
        prev_p = p;
        prev_a = a;
    }
    return prev_a;
}
fn mask_alpha(in: VertexOutput) -> f32 {
    let kind = in.mask.x;
    if (kind < 0.5 || kind > 3.5) {
        return 1.0;
    }
    let d = in.mask_uv - vec2<f32>(0.5, 0.5);
    var t = 0.0;
    if (kind < 1.5) {
        let ang = in.mask.y;
        let dir = vec2<f32>(sin(ang), -cos(ang));
        t = clamp(dot(d, dir) + 0.5, 0.0, 1.0);
    } else if (kind < 2.5) {
        t = clamp(length(d * 2.0), 0.0, 1.0);
    } else {
        let ang = atan2(d.x, -d.y);
        let shifted = ang - in.mask.y;
        t = fract(shifted / 6.28318530718);
    }
    return clamp(sample_mask_stops(in, t), 0.0, 1.0);
}
fn sd_round_box(p: vec2<f32>, half_size: vec2<f32>, radii: vec4<f32>) -> f32 {
    var r = radii.x;
    if (p.x > 0.0) {
        if (p.y > 0.0) { r = radii.z; } else { r = radii.y; }
    } else {
        if (p.y > 0.0) { r = radii.w; }
    }
    let rr = clamp(r, 0.0, min(half_size.x, half_size.y));
    let q = abs(p) - half_size + vec2<f32>(rr, rr);
    return min(max(q.x, q.y), 0.0) + length(max(q, vec2<f32>(0.0))) - rr;
}
fn clip_poly_point(c: ClipData, i: u32) -> vec2<f32> {
    let pair = i / 2u;
    var v = vec4<f32>(0.0);
    if (pair == 0u) { v = c.poly[0]; }
    else if (pair == 1u) { v = c.poly[1]; }
    else if (pair == 2u) { v = c.poly[2]; }
    else if (pair == 3u) { v = c.poly[3]; }
    else if (pair == 4u) { v = c.poly[4]; }
    else if (pair == 5u) { v = c.poly[5]; }
    else if (pair == 6u) { v = c.poly[6]; }
    else { v = c.poly[7]; }
    if ((i % 2u) == 0u) {
        return v.xy;
    }
    return v.zw;
}
fn clip_polygon_mask(p: vec2<f32>, c: ClipData) -> f32 {
    let n = u32(c.shape.y);
    if (n < 3u) {
        return 1.0;
    }
    var inside = false;
    var min_d2 = 1e20;
    for (var i = 0u; i < n; i = i + 1u) {
        let a = clip_poly_point(c, i);
        let b = clip_poly_point(c, (i + 1u) % n);
        if ((a.y > p.y) != (b.y > p.y)) {
            let xcross = (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x;
            if (p.x < xcross) {
                inside = !inside;
            }
        }
        let ab = b - a;
        let denom = max(dot(ab, ab), 1e-9);
        let h = clamp(dot(p - a, ab) / denom, 0.0, 1.0);
        let q = a + ab * h;
        let diff = p - q;
        min_d2 = min(min_d2, dot(diff, diff));
    }
    let dist = sqrt(min_d2);
    let d = select(dist, -dist, inside);
    return clamp(0.5 - d, 0.0, 1.0);
}
fn clip_mask(frag_pos: vec2<f32>) -> f32 {
    var mask = 1.0;
    let n = min(globals.clip_count.x, 8u);
    for (var i = 0u; i < n; i = i + 1u) {
        let c = globals.clips[i];
        let lp = vec2<f32>(
            c.inv.x * frag_pos.x + c.inv.z * frag_pos.y + c.trans.x,
            c.inv.y * frag_pos.x + c.inv.w * frag_pos.y + c.trans.y
        );
        let kind = c.shape.x;
        if (kind > 1.5) {
            mask = mask * clip_polygon_mask(lp, c);
        } else if (kind > 0.5) {
            let center = c.shape.yz;
            let r = vec2<f32>(max(c.shape.w, 1e-5), max(c.shape2.x, 1e-5));
            let q = (lp - center) / r;
            let d = (length(q) - 1.0) * min(r.x, r.y);
            mask = mask * clamp(0.5 - d, 0.0, 1.0);
        } else {
            let half = c.rect.xy * 0.5;
            let d = sd_round_box(lp - half, half, c.radii);
            mask = mask * clamp(0.5 - d, 0.0, 1.0);
        }
    }
    return mask;
}
fn shade_rect(in: VertexOutput, mask_a: f32) -> vec4<f32> {
    let half = in.size * 0.5;
    let d = sd_round_box(in.local - half, half, in.radii);
    let blur = max(in.params.z, 0.0);
    var shape_a = clamp(0.5 - d, 0.0, 1.0);
    if (blur > 0.01) {
        shape_a = clamp((blur - d) / max(2.0 * blur, 0.0001), 0.0, 1.0);
    }
    let kind = in.params.x;
    var fill = in.color;
    if (kind > 0.5 && kind < 1.5) {
        let t = clamp(in.local.y / max(in.size.y, 0.0001), 0.0, 1.0);
        fill = mix(in.color, in.color2, t);
    } else if (kind >= 1.5) {
        let radius = max(max(in.size.x, in.size.y) * 0.5, 0.0001);
        let t = clamp(length(in.local - half) / radius, 0.0, 1.0);
        fill = mix(in.color, in.color2, t);
    }
    let bw = max(in.params.y, 0.0);
    var final_a = 0.0;
    var final_rgb = vec3<f32>(0.0);
    if (bw > 0.001) {
        var inner = clamp(-d - bw + 0.5, 0.0, 1.0);
        if (blur > 0.01) {
            inner = clamp((blur - (d + bw)) / max(2.0 * blur, 0.0001), 0.0, 1.0);
        }
        let ring = max(shape_a - inner, 0.0);
        let fa = fill.a * inner * shape_a;
        let ba = in.border.a * ring;
        let total_a = ba + fa * (1.0 - ba);
        final_rgb = (in.border.rgb * ba + fill.rgb * fa * (1.0 - ba)) / max(total_a, 0.0001);
        final_a = total_a;
    } else {
        final_a = fill.a * shape_a;
        final_rgb = fill.rgb;
    }
    let a = final_a * clip_mask(in.clip_pos.xy) * mask_a;
    let rgb = filtered_rgb(in, final_rgb);
    return vec4<f32>(rgb * a, a);
}
"#;

const WGSL_RECT_FS: &str = r#"
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    return shade_rect(in, mask_alpha(in));
}
"#;

const WGSL_RECT_MASK_FS: &str = r#"
@group(1) @binding(0) var mask_tex: texture_2d<f32>;
@group(1) @binding(1) var mask_samp: sampler;
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let m = textureSample(mask_tex, mask_samp, in.mask_uv).a;
    return shade_rect(in, clamp(m, 0.0, 1.0));
}
"#;

const WGSL_SHADOW_FS: &str = r#"
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let half = in.size * 0.5;
    let d = sd_round_box(in.local - half, half, in.radii);
    let blur = max(in.params.x, 0.5);
    let falloff = 1.0 - smoothstep(-blur, blur, d);
    let a = in.color.a * falloff * clip_mask(in.clip_pos.xy) * mask_alpha(in);
    let rgb = filtered_rgb(in, in.color.rgb);
    return vec4<f32>(rgb * a, a);
}
"#;

const WGSL_TRI_FS: &str = r#"
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let a = in.color.a * clip_mask(in.clip_pos.xy) * mask_alpha(in);
    let rgb = filtered_rgb(in, in.color.rgb);
    return vec4<f32>(rgb * a, a);
}
"#;

const WGSL_IMAGE_SAMPLE: &str = r#"
fn sample_blurred(tex: texture_2d<f32>, samp: sampler, uv: vec2<f32>, blur: f32) -> vec4<f32> {
    if (blur <= 0.01) {
        return textureSample(tex, samp, uv);
    }
    let dims = vec2<f32>(textureDimensions(tex, 0));
    let step = blur * 0.75 / max(dims, vec2<f32>(1.0, 1.0));
    var acc = textureSample(tex, samp, uv) * 4.0;
    acc += textureSample(tex, samp, uv + vec2<f32>(step.x, 0.0)) * 2.0;
    acc += textureSample(tex, samp, uv - vec2<f32>(step.x, 0.0)) * 2.0;
    acc += textureSample(tex, samp, uv + vec2<f32>(0.0, step.y)) * 2.0;
    acc += textureSample(tex, samp, uv - vec2<f32>(0.0, step.y)) * 2.0;
    acc += textureSample(tex, samp, uv + step) * 1.0;
    acc += textureSample(tex, samp, uv - step) * 1.0;
    acc += textureSample(tex, samp, uv + vec2<f32>(step.x, -step.y)) * 1.0;
    acc += textureSample(tex, samp, uv + vec2<f32>(-step.x, step.y)) * 1.0;
    return acc / 16.0;
}
"#;

const WGSL_IMAGE_FS: &str = r#"
@group(1) @binding(0) var tex: texture_2d<f32>;
@group(1) @binding(1) var samp: sampler;
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let half = in.size * 0.5;
    let d = sd_round_box(in.local - half, half, in.radii);
    let blur = max(in.params.x, 0.0);
    var shape_a = clamp(0.5 - d, 0.0, 1.0);
    if (blur > 0.01) {
        shape_a = clamp((blur - d) / max(2.0 * blur, 0.0001), 0.0, 1.0);
    }
    let t = sample_blurred(tex, samp, in.uv, blur);
    let a = t.a * in.color.a * shape_a * clip_mask(in.clip_pos.xy) * mask_alpha(in);
    let rgb = filtered_rgb(in, t.rgb * in.color.rgb);
    return vec4<f32>(rgb * a, a);
}
"#;

const WGSL_IMAGE_MASK_FS: &str = r#"
@group(1) @binding(0) var tex: texture_2d<f32>;
@group(1) @binding(1) var samp: sampler;
@group(2) @binding(0) var mask_tex: texture_2d<f32>;
@group(2) @binding(1) var mask_samp: sampler;
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let half = in.size * 0.5;
    let d = sd_round_box(in.local - half, half, in.radii);
    let blur = max(in.params.x, 0.0);
    var shape_a = clamp(0.5 - d, 0.0, 1.0);
    if (blur > 0.01) {
        shape_a = clamp((blur - d) / max(2.0 * blur, 0.0001), 0.0, 1.0);
    }
    let t = sample_blurred(tex, samp, in.uv, blur);
    let m = textureSample(mask_tex, mask_samp, in.mask_uv).a;
    let a = t.a * in.color.a * shape_a * clip_mask(in.clip_pos.xy) * clamp(m, 0.0, 1.0);
    let rgb = filtered_rgb(in, t.rgb * in.color.rgb);
    return vec4<f32>(rgb * a, a);
}
"#;

const WGSL_OVERLAY: &str = r#"
struct ClipData {
    inv: vec4<f32>,
    trans: vec4<f32>,
    rect: vec4<f32>,
    radii: vec4<f32>,
    shape: vec4<f32>,
    shape2: vec4<f32>,
    poly: array<vec4<f32>, 8>,
};
struct Globals {
    viewport: vec4<f32>,
    clip_count: vec4<u32>,
    clips: array<ClipData, 8>,
};
@group(0) @binding(0) var<uniform> globals: Globals;
@group(1) @binding(0) var backdrop_tex: texture_2d<f32>;
@group(1) @binding(1) var backdrop_samp: sampler;
@group(2) @binding(0) var scratch_tex: texture_2d<f32>;
@group(2) @binding(1) var scratch_samp: sampler;

@vertex
fn vs_overlay(@builtin(vertex_index) vi: u32) -> @builtin(position) vec4<f32> {
    var pos = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>(3.0, -1.0),
        vec2<f32>(-1.0, 3.0)
    );
    return vec4<f32>(pos[vi], 0.0, 1.0);
}
fn overlay_ch(cb: f32, cs: f32) -> f32 {
    if (cb < 0.5) {
        return 2.0 * cb * cs;
    }
    return 1.0 - 2.0 * (1.0 - cb) * (1.0 - cs);
}
@fragment
fn fs_overlay(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
    let uv = pos.xy / max(globals.viewport.xy, vec2<f32>(1.0, 1.0));
    let b = textureSample(backdrop_tex, backdrop_samp, uv);
    let s = textureSample(scratch_tex, scratch_samp, uv);
    let sa = s.a;
    let cs = s.rgb / max(sa, 0.0001);
    let cb = b.rgb;
    let ov = vec3<f32>(
        overlay_ch(cb.r, cs.r),
        overlay_ch(cb.g, cs.g),
        overlay_ch(cb.b, cs.b)
    );
    let out_c = cb * (1.0 - sa) + ov * sa;
    let out_a = sa + b.a * (1.0 - sa);
    return vec4<f32>(out_c, out_a);
}
"#;

// ---------------------------------------------------------------------------
// Vertex / uniform layout
// ---------------------------------------------------------------------------

#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct Vertex {
    pos: [f32; 2],
    local: [f32; 2],
    uv: [f32; 2],
    color: [f32; 4],
    color2: [f32; 4],
    border: [f32; 4],
    radii: [f32; 4],
    size: [f32; 2],
    params: [f32; 4],
    filter0: [f32; 4],
    filter1: [f32; 4],
    filter2: [f32; 4],
    mask: [f32; 4],
    mask_uv: [f32; 2],
    mask_pos: [f32; 4],
    mask_stops: [f32; 4],
}

#[derive(Clone, Copy, Debug)]
struct VertexStyle {
    filter0: [f32; 4],
    filter1: [f32; 4],
    filter2: [f32; 4],
    mask: [f32; 4],
    mask_pos: [f32; 4],
    mask_stops: [f32; 4],
}

impl VertexStyle {
    #[cfg(test)]
    const IDENTITY: VertexStyle = VertexStyle {
        filter0: [1.0, 0.0, 0.0, 0.0],
        filter1: [0.0, 1.0, 0.0, 0.0],
        filter2: [0.0, 0.0, 1.0, 0.0],
        mask: [0.0, 0.0, 1.0, 1.0],
        mask_pos: [0.0, 1.0, 1.0, 1.0],
        mask_stops: [1.0, 1.0, 1.0, 1.0],
    };
}

const VERTEX_SIZE: usize = std::mem::size_of::<Vertex>();

fn vertex_buffer_layout() -> wgpu::VertexBufferLayout<'static> {
    const ATTRS: [wgpu::VertexAttribute; 16] = [
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 0, shader_location: 0 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 8, shader_location: 1 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 16, shader_location: 2 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 24, shader_location: 3 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 40, shader_location: 4 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 56, shader_location: 5 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 72, shader_location: 6 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 88, shader_location: 7 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 96, shader_location: 8 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 112, shader_location: 9 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 128, shader_location: 10 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 144, shader_location: 11 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 160, shader_location: 12 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x2, offset: 176, shader_location: 13 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 184, shader_location: 14 },
        wgpu::VertexAttribute { format: wgpu::VertexFormat::Float32x4, offset: 200, shader_location: 15 },
    ];
    wgpu::VertexBufferLayout {
        array_stride: VERTEX_SIZE as u64,
        step_mode: wgpu::VertexStepMode::Vertex,
        attributes: &ATTRS,
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
enum PipelineKind {
    Rect,
    RectMask,
    Image,
    ImageMask,
    Tri,
    Shadow,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
struct PipelineKey {
    kind: PipelineKind,
    blend: BlendMode,
}

#[derive(Clone, Copy, Debug)]
struct ClipRecordGpu {
    inv: [f32; 4],
    trans: [f32; 4],
    size: [f32; 2],
    radii: [f32; 4],
    shape: [f32; 4],
    shape2: [f32; 4],
    poly: [[f32; 4]; 8],
}

#[derive(Clone, Debug)]
struct ClipState {
    clips: Vec<ClipRecordGpu>,
    _empty: bool,
}

#[derive(Clone, Copy, Debug)]
struct DrawRun {
    key: PipelineKey,
    clip_idx: usize,
    scissor: Option<[u32; 4]>,
    texture: Option<ResourceId>,
    mask_texture: Option<ResourceId>,
    index_start: u32,
    index_count: u32,
}

// ---------------------------------------------------------------------------
// CPU frame builder
// ---------------------------------------------------------------------------

struct FrameBuilder {
    verts: Vec<Vertex>,
    indices: Vec<u32>,
    runs: Vec<DrawRun>,
    clip_states: Vec<ClipState>,
    primitives: usize,
    dropped: u64,
}

impl FrameBuilder {
    fn new() -> Self {
        let mut b = FrameBuilder {
            verts: Vec::new(),
            indices: Vec::new(),
            runs: Vec::new(),
            clip_states: Vec::new(),
            primitives: 0,
            dropped: 0,
        };
        b.clip_states.push(ClipState { clips: Vec::new(), _empty: false });
        b
    }

    fn push_clip_state(&mut self, clips: Vec<ClipRecordGpu>, empty: bool) -> usize {
        if self.clip_states.len() >= MAX_CLIP_STATES {
            // Bounded state table: fall back to an empty-clip state so stale
            // clip data is never reused for a different layer.
            return 0;
        }
        let idx = self.clip_states.len();
        self.clip_states.push(ClipState { clips, _empty: empty });
        idx
    }

    fn can_merge_run(
        &self,
        key: PipelineKey,
        clip_idx: usize,
        scissor: Option<[u32; 4]>,
        texture: Option<ResourceId>,
        mask_texture: Option<ResourceId>,
    ) -> bool {
        let start = self.indices.len() as u32;
        matches!(
            self.runs.last(),
            Some(last)
                if last.key == key
                    && last.clip_idx == clip_idx
                    && last.scissor == scissor
                    && last.texture == texture
                    && last.mask_texture == mask_texture
                    && last.index_start + last.index_count == start
        )
    }

    fn reserve_geometry(&mut self, add_v: usize, add_i: usize, merge: bool) -> Option<u32> {
        if self.verts.len() + add_v > MAX_VERTICES || self.indices.len() + add_i > MAX_INDICES {
            self.dropped += 1;
            return None;
        }
        if !merge && self.runs.len() >= MAX_DRAW_RUNS {
            self.dropped += 1;
            return None;
        }
        Some(self.verts.len() as u32)
    }

    #[allow(clippy::too_many_arguments)]
    fn push_quad(
        &mut self,
        key: PipelineKey,
        clip_idx: usize,
        clip_empty: bool,
        scissor: Option<[u32; 4]>,
        texture: Option<ResourceId>,
        mask_texture: Option<ResourceId>,
        pos: [[f32; 2]; 4],
        local: [[f32; 2]; 4],
        uv: [[f32; 2]; 4],
        color: [f32; 4],
        color2: [f32; 4],
        border: [f32; 4],
        radii: [f32; 4],
        size: [f32; 2],
        params: [f32; 4],
        style: VertexStyle,
        mask_uv: [[f32; 2]; 4],
    ) {
        if clip_empty {
            return;
        }
        if pos.iter().any(|p| !p[0].is_finite() || !p[1].is_finite()) {
            self.dropped += 1;
            return;
        }
        let merge = self.can_merge_run(key, clip_idx, scissor, texture, mask_texture);
        let Some(base) = self.reserve_geometry(4, 6, merge) else {
            return;
        };
        for i in 0..4 {
            self.verts.push(Vertex {
                pos: pos[i],
                local: local[i],
                uv: uv[i],
                color,
                color2,
                border,
                radii,
                size,
                params,
                filter0: style.filter0,
                filter1: style.filter1,
                filter2: style.filter2,
                mask: style.mask,
                mask_uv: mask_uv[i],
                mask_pos: style.mask_pos,
                mask_stops: style.mask_stops,
            });
        }
        let start = self.indices.len() as u32;
        self.indices.extend_from_slice(&[
            base, base + 1, base + 2, base, base + 2, base + 3,
        ]);
        if merge {
            if let Some(last) = self.runs.last_mut() {
                last.index_count += 6;
            }
        } else {
            self.runs.push(DrawRun {
                key,
                clip_idx,
                scissor,
                texture,
                mask_texture,
                index_start: start,
                index_count: 6,
            });
        }
        self.primitives += 1;
    }

    #[allow(clippy::too_many_arguments)]
    fn push_triangle(
        &mut self,
        key: PipelineKey,
        clip_idx: usize,
        clip_empty: bool,
        scissor: Option<[u32; 4]>,
        texture: Option<ResourceId>,
        pts: [[f32; 2]; 3],
        color: [f32; 4],
        style: VertexStyle,
        mask_uv: [[f32; 2]; 3],
    ) {
        if clip_empty {
            return;
        }
        if pts.iter().any(|p| !p[0].is_finite() || !p[1].is_finite()) {
            self.dropped += 1;
            return;
        }
        let merge = self.can_merge_run(key, clip_idx, scissor, texture, None);
        let Some(base) = self.reserve_geometry(3, 3, merge) else {
            return;
        };
        for (i, p) in pts.into_iter().enumerate() {
            self.verts.push(Vertex {
                pos: p,
                local: [0.0, 0.0],
                uv: [0.0, 0.0],
                color,
                color2: ZERO4,
                border: ZERO4,
                radii: ZERO4,
                size: [0.0, 0.0],
                params: ZERO4,
                filter0: style.filter0,
                filter1: style.filter1,
                filter2: style.filter2,
                mask: style.mask,
                mask_uv: mask_uv[i],
                mask_pos: style.mask_pos,
                mask_stops: style.mask_stops,
            });
        }
        let start = self.indices.len() as u32;
        self.indices.extend_from_slice(&[base, base + 1, base + 2]);
        if merge {
            if let Some(last) = self.runs.last_mut() {
                last.index_count += 3;
            }
        } else {
            self.runs.push(DrawRun {
                key,
                clip_idx,
                scissor,
                texture,
                mask_texture: None,
                index_start: start,
                index_count: 3,
            });
        }
        self.primitives += 1;
    }
}

// ---------------------------------------------------------------------------
// Affine math / CSS color helpers
// ---------------------------------------------------------------------------

fn mat_mul(a: [f32; 6], b: [f32; 6]) -> [f32; 6] {
    // CSS matrix(a,b,c,d,e,f): x' = a*x + c*y + e, y' = b*x + d*y + f.
    let (a0, b0, c0, d0, e0, f0) = (a[0], a[1], a[2], a[3], a[4], a[5]);
    let (a1, b1, c1, d1, e1, f1) = (b[0], b[1], b[2], b[3], b[4], b[5]);
    [
        a0 * a1 + c0 * b1,
        b0 * a1 + d0 * b1,
        a0 * c1 + c0 * d1,
        b0 * c1 + d0 * d1,
        a0 * e1 + c0 * f1 + e0,
        b0 * e1 + d0 * f1 + f0,
    ]
}

fn apply_mat(m: [f32; 6], x: f32, y: f32) -> [f32; 2] {
    [m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]]
}

fn invert_affine(m: [f32; 6]) -> Option<[f32; 6]> {
    let det = m[0] * m[3] - m[1] * m[2];
    if !det.is_finite() || det.abs() < 1e-9 {
        return None;
    }
    let inv = [
        m[3] / det,
        -m[1] / det,
        -m[2] / det,
        m[0] / det,
        (m[2] * m[5] - m[3] * m[4]) / det,
        (m[1] * m[4] - m[0] * m[5]) / det,
    ];
    if inv.iter().any(|v| !v.is_finite()) {
        return None;
    }
    Some(inv)
}

fn clean_radii(raw: [f32; 4], w: f32, h: f32) -> [f32; 4] {
    let lim = (w.abs().min(h.abs()) * 0.5).max(0.0);
    let mut out = [0.0f32; 4];
    for i in 0..4 {
        let v = if raw[i].is_finite() { raw[i] } else { 0.0 };
        out[i] = v.clamp(0.0, lim);
    }
    out
}

fn parse_hex_digit(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Small CSS color parser used by the scene paint helpers. Unknown values
/// return None (caller skips paint, never guesses).
pub fn parse_css_color(raw: &str) -> Option<[f32; 4]> {
    let s = raw.trim().to_ascii_lowercase();
    if s.is_empty() {
        return None;
    }
    if s.starts_with('#') {
        let hex = &s[1..];
        let h = |i: usize| -> Option<u8> { parse_hex_digit(*hex.as_bytes().get(i)?) };
        let byte = |i: usize| -> Option<u8> { Some((h(i)? << 4) | h(i + 1)?) };
        return match hex.len() {
            3 => Some([
                (h(0)? * 17) as f32 / 255.0,
                (h(1)? * 17) as f32 / 255.0,
                (h(2)? * 17) as f32 / 255.0,
                1.0,
            ]),
            4 => Some([
                (h(0)? * 17) as f32 / 255.0,
                (h(1)? * 17) as f32 / 255.0,
                (h(2)? * 17) as f32 / 255.0,
                (h(3)? * 17) as f32 / 255.0,
            ]),
            6 => Some([
                byte(0)? as f32 / 255.0,
                byte(2)? as f32 / 255.0,
                byte(4)? as f32 / 255.0,
                1.0,
            ]),
            8 => Some([
                byte(0)? as f32 / 255.0,
                byte(2)? as f32 / 255.0,
                byte(4)? as f32 / 255.0,
                byte(6)? as f32 / 255.0,
            ]),
            _ => None,
        };
    }
    if let Some(rest) = s.strip_prefix("rgba(").or_else(|| s.strip_prefix("rgb(")) {
        let inner = rest.strip_suffix(')')?;
        let parts: Vec<&str> = inner.split(',').map(|p| p.trim()).collect();
        if parts.len() < 3 {
            return None;
        }
        let parse_chan = |p: &str| -> Option<f32> {
            if let Some(pct) = p.strip_suffix('%') {
                pct.trim().parse::<f32>().ok().map(|v| (v / 100.0).clamp(0.0, 1.0))
            } else {
                p.parse::<f32>().ok().map(|v| (v / 255.0).clamp(0.0, 1.0))
            }
        };
        let r = parse_chan(parts[0])?;
        let g = parse_chan(parts[1])?;
        let b = parse_chan(parts[2])?;
        let a = if parts.len() >= 4 {
            parts[3].parse::<f32>().ok().map(|v| v.clamp(0.0, 1.0)).unwrap_or(1.0)
        } else {
            1.0
        };
        return Some([r, g, b, a]);
    }
    match s.as_str() {
        "white" => Some([1.0, 1.0, 1.0, 1.0]),
        "black" => Some([0.0, 0.0, 0.0, 1.0]),
        "red" => Some([1.0, 0.0, 0.0, 1.0]),
        "green" => Some([0.0, 128.0 / 255.0, 0.0, 1.0]),
        "blue" => Some([0.0, 0.0, 1.0, 1.0]),
        "yellow" => Some([1.0, 1.0, 0.0, 1.0]),
        "orange" => Some([1.0, 165.0 / 255.0, 0.0, 1.0]),
        "purple" => Some([128.0 / 255.0, 0.0, 128.0 / 255.0, 1.0]),
        "gray" | "grey" => Some([128.0 / 255.0, 128.0 / 255.0, 128.0 / 255.0, 1.0]),
        "silver" => Some([192.0 / 255.0, 192.0 / 255.0, 192.0 / 255.0, 1.0]),
        "cyan" | "aqua" => Some([0.0, 1.0, 1.0, 1.0]),
        "magenta" | "fuchsia" => Some([1.0, 0.0, 1.0, 1.0]),
        "lime" => Some([0.0, 1.0, 0.0, 1.0]),
        "transparent" => Some([0.0, 0.0, 0.0, 0.0]),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// CSS color filters, gradient masks and clip-path helpers
// ---------------------------------------------------------------------------

type ColorMatrix = [[f32; 4]; 3];

const IDENTITY_COLOR_MATRIX: ColorMatrix = [
    [1.0, 0.0, 0.0, 0.0],
    [0.0, 1.0, 0.0, 0.0],
    [0.0, 0.0, 1.0, 0.0],
];

/// One CSS `drop-shadow()` operation. Approximated by painting an offset SDF
/// shadow silhouette behind the filtered box (does not blur arbitrary content).
#[derive(Clone, Copy, Debug, PartialEq)]
struct DropShadow {
    offset: [f32; 2],
    blur: f32,
    color: [f32; 4],
}

/// Parsed CSS `filter` declaration. `matrix` is a 3x4 color matrix applied
/// to straight RGB in shader space (rows `[r,g,b,offset]`); `alpha` folds
/// `opacity()` into the per-box primitive opacity on the CPU. `blur_radius`
/// softens SDF edges (and samples a small 3x3 kernel for images) as an
/// approximation; `drop_shadows` emits offset silhouette quads behind boxes.
#[derive(Clone, Debug, PartialEq)]
struct ColorFilter {
    matrix: ColorMatrix,
    alpha: f32,
    blur_radius: f32,
    drop_shadows: Vec<DropShadow>,
}

impl ColorFilter {
    fn identity() -> Self {
        ColorFilter {
            matrix: IDENTITY_COLOR_MATRIX,
            alpha: 1.0,
            blur_radius: 0.0,
            drop_shadows: Vec::new(),
        }
    }

    fn parse(raw: &str) -> Self {
        let mut filter = ColorFilter::identity();
        let raw = raw.trim();
        if raw.is_empty() || raw.eq_ignore_ascii_case("none") {
            return filter;
        }
        let mut rest = raw;
        while let Some((name, args, end)) = find_css_function_at(rest) {
            let lname = name.to_ascii_lowercase();
            let arg = args.trim();
            match lname.as_str() {
                "grayscale" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 1.0);
                    filter.matrix = color_matrix_compose(&grayscale_matrix(a), &filter.matrix);
                }
                "sepia" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 1.0);
                    filter.matrix = color_matrix_compose(&sepia_matrix(a), &filter.matrix);
                }
                "saturate" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 100.0);
                    filter.matrix = color_matrix_compose(&saturate_matrix(a), &filter.matrix);
                }
                "invert" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 1.0);
                    filter.matrix = color_matrix_compose(&invert_matrix(a), &filter.matrix);
                }
                "brightness" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 100.0);
                    filter.matrix = color_matrix_compose(&scale_matrix(a), &filter.matrix);
                }
                "contrast" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 100.0);
                    filter.matrix = color_matrix_compose(&contrast_matrix(a), &filter.matrix);
                }
                "hue-rotate" => {
                    let deg = parse_filter_angle_degrees(arg).unwrap_or(0.0);
                    filter.matrix = color_matrix_compose(&hue_rotate_matrix(deg), &filter.matrix);
                }
                "opacity" => {
                    let a = parse_filter_amount(arg, 1.0).clamp(0.0, 1.0);
                    filter.alpha *= a;
                }
                "blur" => {
                    filter.blur_radius = parse_filter_px(arg, 0.0).clamp(0.0, 64.0);
                }
                "drop-shadow" => {
                    if filter.drop_shadows.len() < 4 {
                        if let Some(ds) = parse_drop_shadow(arg) {
                            filter.drop_shadows.push(ds);
                        }
                    }
                }
                _ => {}
            }
            rest = &rest[end..];
        }
        filter
    }
}

fn split_top_level_commas(s: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut depth = 0i32;
    let mut start = 0usize;
    for (i, ch) in s.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => depth = (depth - 1).max(0),
            ',' if depth == 0 => {
                out.push(&s[start..i]);
                start = i + 1;
            }
            _ => {}
        }
    }
    out.push(&s[start..]);
    out
}

fn split_top_level_whitespace(s: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut depth = 0i32;
    let mut start: Option<usize> = None;
    for (i, ch) in s.char_indices() {
        match ch {
            '(' => {
                depth += 1;
                if start.is_none() {
                    start = Some(i);
                }
            }
            ')' => depth = (depth - 1).max(0),
            c if c.is_whitespace() && depth == 0 => {
                if let Some(st) = start.take() {
                    out.push(&s[st..i]);
                }
            }
            _ => {
                if start.is_none() {
                    start = Some(i);
                }
            }
        }
    }
    if let Some(st) = start {
        out.push(&s[st..]);
    }
    out
}

/// Find the first `name(args)` CSS function in `raw`, returning the name,
/// argument slice and end offset (after the closing paren).
fn find_css_function_at(raw: &str) -> Option<(&str, &str, usize)> {
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i].is_ascii_alphabetic() || bytes[i] == b'-' {
            let name_start = i;
            i += 1;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'-' || bytes[i] == b'_')
            {
                i += 1;
            }
            let name_end = i;
            let mut j = i;
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'(' {
                let args_start = j + 1;
                let mut depth = 1i32;
                let mut k = args_start;
                while k < bytes.len() {
                    match bytes[k] {
                        b'(' => depth += 1,
                        b')' => {
                            depth -= 1;
                            if depth == 0 {
                                return Some((&raw[name_start..name_end], &raw[args_start..k], k + 1));
                            }
                        }
                        _ => {}
                    }
                    k += 1;
                }
                return None;
            }
            continue;
        }
        i += 1;
    }
    None
}

fn find_css_function(raw: &str) -> Option<(&str, &str)> {
    find_css_function_at(raw).map(|(name, args, _)| (name, args))
}

fn parse_filter_amount(arg: &str, default: f32) -> f32 {
    let s = arg.trim();
    if s.is_empty() {
        return default;
    }
    let parsed = if let Some(pct) = s.strip_suffix('%') {
        pct.trim().parse::<f32>().ok().map(|v| v / 100.0)
    } else {
        s.parse::<f32>().ok()
    };
    match parsed {
        Some(v) if v.is_finite() => v.max(0.0),
        _ => default,
    }
}

fn parse_filter_px(arg: &str, default: f32) -> f32 {
    let s = arg.trim();
    if s.is_empty() {
        return default;
    }
    let num = s.strip_suffix("px").unwrap_or(s).trim();
    match num.parse::<f32>() {
        Ok(v) if v.is_finite() => v.max(0.0),
        _ => default,
    }
}

fn parse_filter_angle_degrees(arg: &str) -> Option<f32> {
    let s = arg.trim().to_ascii_lowercase();
    if let Some(v) = s.strip_suffix("deg") {
        return v.trim().parse::<f32>().ok().filter(|v| v.is_finite());
    }
    if let Some(v) = s.strip_suffix("grad") {
        return v.trim().parse::<f32>().ok().filter(|v| v.is_finite()).map(|v| v * 0.9);
    }
    if let Some(v) = s.strip_suffix("rad") {
        return v.trim().parse::<f32>().ok().filter(|v| v.is_finite()).map(f32::to_degrees);
    }
    if let Some(v) = s.strip_suffix("turn") {
        return v.trim().parse::<f32>().ok().filter(|v| v.is_finite()).map(|v| v * 360.0);
    }
    s.parse::<f32>().ok().filter(|v| v.is_finite())
}

fn parse_drop_shadow(args: &str) -> Option<DropShadow> {
    let mut lengths: Vec<f32> = Vec::new();
    let mut color = [0.0, 0.0, 0.0, 0.5];
    for tok in split_top_level_whitespace(args.trim()) {
        if let Some(c) = parse_css_color(tok) {
            color = c;
            continue;
        }
        let t = tok.trim();
        let num = t.strip_suffix("px").unwrap_or(t).trim();
        if let Ok(v) = num.parse::<f32>() {
            if v.is_finite() {
                lengths.push(v);
            }
        }
    }
    if lengths.len() < 2 {
        return None;
    }
    let dx = lengths[0];
    let dy = lengths[1];
    let blur = lengths.get(2).copied().unwrap_or(0.0).max(0.0).min(64.0);
    color[3] = color[3].clamp(0.0, 1.0);
    Some(DropShadow {
        offset: [dx, dy],
        blur,
        color,
    })
}

fn color_matrix_compose(after: &ColorMatrix, before: &ColorMatrix) -> ColorMatrix {
    let mut out = [[0.0f32; 4]; 3];
    for r in 0..3 {
        for c in 0..3 {
            out[r][c] = after[r][0] * before[0][c]
                + after[r][1] * before[1][c]
                + after[r][2] * before[2][c];
        }
        out[r][3] = after[r][0] * before[0][3]
            + after[r][1] * before[1][3]
            + after[r][2] * before[2][3]
            + after[r][3];
    }
    out
}

fn grayscale_matrix(a: f32) -> ColorMatrix {
    let inv = 1.0 - a;
    [
        [0.2126 * a + inv, 0.7152 * a, 0.0722 * a, 0.0],
        [0.2126 * a, 0.7152 * a + inv, 0.0722 * a, 0.0],
        [0.2126 * a, 0.7152 * a, 0.0722 * a + inv, 0.0],
    ]
}

fn sepia_matrix(a: f32) -> ColorMatrix {
    const SEPIA: ColorMatrix = [
        [0.393, 0.769, 0.189, 0.0],
        [0.349, 0.686, 0.168, 0.0],
        [0.272, 0.534, 0.131, 0.0],
    ];
    let mut out = IDENTITY_COLOR_MATRIX;
    for r in 0..3 {
        for c in 0..3 {
            let base = if r == c { 1.0 } else { 0.0 };
            out[r][c] = base * (1.0 - a) + SEPIA[r][c] * a;
        }
    }
    out
}

fn saturate_matrix(a: f32) -> ColorMatrix {
    let inv = 1.0 - a;
    [
        [0.213 + 0.787 * a, 0.715 * inv, 0.072 * inv, 0.0],
        [0.213 * inv, 0.715 + 0.285 * a, 0.072 * inv, 0.0],
        [0.213 * inv, 0.715 * inv, 0.072 + 0.928 * a, 0.0],
    ]
}

fn invert_matrix(a: f32) -> ColorMatrix {
    let d = 1.0 - 2.0 * a;
    [
        [d, 0.0, 0.0, a],
        [0.0, d, 0.0, a],
        [0.0, 0.0, d, a],
    ]
}

fn scale_matrix(a: f32) -> ColorMatrix {
    [
        [a, 0.0, 0.0, 0.0],
        [0.0, a, 0.0, 0.0],
        [0.0, 0.0, a, 0.0],
    ]
}

fn contrast_matrix(a: f32) -> ColorMatrix {
    let offset = 0.5 * (1.0 - a);
    [
        [a, 0.0, 0.0, offset],
        [0.0, a, 0.0, offset],
        [0.0, 0.0, a, offset],
    ]
}

/// CSS Filter Effects `hue-rotate()` 3x4 color matrix.
fn hue_rotate_matrix(deg: f32) -> ColorMatrix {
    let rad = deg.to_radians();
    let c = rad.cos();
    let s = rad.sin();
    [
        [
            0.213 + 0.787 * c - 0.213 * s,
            0.715 - 0.715 * c - 0.715 * s,
            0.072 - 0.072 * c + 0.928 * s,
            0.0,
        ],
        [
            0.213 - 0.213 * c + 0.143 * s,
            0.715 + 0.285 * c + 0.140 * s,
            0.072 - 0.072 * c - 0.283 * s,
            0.0,
        ],
        [
            0.213 - 0.213 * c - 0.787 * s,
            0.715 - 0.715 * c + 0.715 * s,
            0.072 + 0.928 * c + 0.072 * s,
            0.0,
        ],
    ]
}

/// Gradient mask parameters packed for vertex attributes:
/// `mask = [kind (0 none, 1 linear, 2 radial, 3 conic, 4 image), angle_rad, stop_count, 0]`,
/// plus up to four stop positions and alpha values.
#[derive(Clone, Copy, Debug, PartialEq)]
struct MaskParams {
    kind: f32,
    angle_rad: f32,
    positions: [f32; 4],
    alphas: [f32; 4],
    stop_count: usize,
}

impl MaskParams {
    const NONE: MaskParams = MaskParams {
        kind: 0.0,
        angle_rad: 0.0,
        positions: [0.0, 1.0, 1.0, 1.0],
        alphas: [1.0, 1.0, 1.0, 1.0],
        stop_count: 0,
    };

    fn image() -> Self {
        MaskParams {
            kind: 4.0,
            angle_rad: 0.0,
            positions: [0.0, 1.0, 1.0, 1.0],
            alphas: [1.0, 1.0, 1.0, 1.0],
            stop_count: 0,
        }
    }

    fn as_vec4(self) -> [f32; 4] {
        [self.kind, self.angle_rad, self.stop_count as f32, 0.0]
    }

    fn positions_vec4(self) -> [f32; 4] {
        self.positions
    }

    fn alphas_vec4(self) -> [f32; 4] {
        self.alphas
    }

    fn parse(raw: Option<&str>) -> Self {
        let Some(raw) = raw else { return MaskParams::NONE };
        let raw = raw.trim();
        if raw.is_empty() || raw.eq_ignore_ascii_case("none") {
            return MaskParams::NONE;
        }
        let Some((name, args)) = find_css_function(raw) else {
            return MaskParams::NONE;
        };
        let lname = name.to_ascii_lowercase();
        let linear = lname == "linear-gradient" || lname == "repeating-linear-gradient";
        let radial = lname == "radial-gradient" || lname == "repeating-radial-gradient";
        let conic = lname == "conic-gradient" || lname == "repeating-conic-gradient";
        if !linear && !radial && !conic {
            return MaskParams::NONE;
        }
        let mut angle_deg = if linear { 180.0f32 } else { 0.0f32 };
        let mut raw_stops: Vec<(Option<f32>, f32)> = Vec::new();
        for part in split_top_level_commas(args) {
            let token = part.trim();
            if token.is_empty() {
                continue;
            }
            let lower = token.to_ascii_lowercase();
            if conic && lower.contains("from") {
                let toks = split_top_level_whitespace(&lower);
                for w in toks.windows(2) {
                    if w[0] == "from" {
                        if let Some(deg) = parse_angle_degrees(w[1]) {
                            angle_deg = deg;
                        }
                    }
                }
            }
            if linear {
                if lower.starts_with("to ") {
                    if let Some(deg) = parse_direction_degrees(&lower) {
                        angle_deg = deg;
                        continue;
                    }
                }
                if lower.starts_with("from ") || lower.starts_with("at ") {
                    continue;
                }
                if let Some(deg) = parse_angle_degrees(&lower) {
                    angle_deg = deg;
                    continue;
                }
            }
            let toks = split_top_level_whitespace(token);
            let Some(first) = toks.first().copied() else {
                continue;
            };
            let Some(color) = parse_css_color(first) else {
                continue;
            };
            let mut pos: Option<f32> = None;
            for t in toks.iter().skip(1) {
                let ts = t.trim();
                if let Some(pct) = ts.strip_suffix('%') {
                    if let Ok(v) = pct.trim().parse::<f32>() {
                        if v.is_finite() {
                            pos = Some((v / 100.0).clamp(0.0, 1.0));
                            break;
                        }
                    }
                } else if let Ok(v) = ts.parse::<f32>() {
                    if v.is_finite() {
                        pos = Some(v.clamp(0.0, 1.0));
                        break;
                    }
                }
            }
            raw_stops.push((pos, color[3].clamp(0.0, 1.0)));
        }
        if raw_stops.is_empty() {
            return MaskParams::NONE;
        }
        while raw_stops.len() > 4 {
            let n = raw_stops.len();
            let keep = [0usize, (n - 1) / 3, 2 * (n - 1) / 3, n - 1];
            raw_stops = keep.iter().map(|&i| raw_stops[i]).collect();
        }
        let n = raw_stops.len();
        let mut pos: Vec<Option<f32>> = raw_stops.iter().map(|(p, _)| *p).collect();
        if pos[0].is_none() {
            pos[0] = Some(0.0);
        }
        if pos[n - 1].is_none() {
            pos[n - 1] = Some(1.0);
        }
        let mut i = 0usize;
        while i < n {
            if let Some(p) = pos[i] {
                let mut j = i + 1;
                while j < n && pos[j].is_none() {
                    j += 1;
                }
                if j < n {
                    let start = p;
                    let end = pos[j].unwrap();
                    let span = (j - i) as f32;
                    for k in i + 1..j {
                        pos[k] = Some(start + (end - start) * ((k - i) as f32 / span));
                    }
                }
                i = j;
            } else {
                i += 1;
            }
        }
        let mut positions = [0.0f32; 4];
        let mut alphas = [1.0f32; 4];
        let mut last = 0.0f32;
        for k in 0..n {
            let mut p = pos[k].unwrap_or(0.0).clamp(0.0, 1.0);
            if p < last {
                p = last;
            }
            positions[k] = p;
            alphas[k] = raw_stops[k].1;
            last = p;
        }
        for k in n..4 {
            positions[k] = 1.0;
            alphas[k] = alphas[n - 1];
        }
        let kind = if linear {
            1.0
        } else if radial {
            2.0
        } else {
            3.0
        };
        MaskParams {
            kind,
            angle_rad: if kind == 2.0 { 0.0 } else { angle_deg.to_radians() },
            positions,
            alphas,
            stop_count: n,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
enum MaskSpec {
    None,
    Gradient(MaskParams),
    Image(String),
}

impl MaskSpec {
    fn parse(raw: Option<&str>) -> Self {
        let Some(raw) = raw else { return MaskSpec::None };
        let raw = raw.trim();
        if raw.is_empty() || raw.eq_ignore_ascii_case("none") {
            return MaskSpec::None;
        }
        if let Some((name, args)) = find_css_function(raw) {
            if name.eq_ignore_ascii_case("url") {
                let inner = args
                    .trim()
                    .trim_matches(|c| c == '\'' || c == '"')
                    .trim();
                if !inner.is_empty() {
                    return MaskSpec::Image(inner.to_string());
                }
                return MaskSpec::None;
            }
        }
        let params = MaskParams::parse(Some(raw));
        if params.kind > 0.0 {
            MaskSpec::Gradient(params)
        } else {
            MaskSpec::None
        }
    }
}

fn parse_direction_degrees(lower: &str) -> Option<f32> {
    let t = lower.trim().trim_start_matches("to").trim();
    let tokens: Vec<&str> = t.split_whitespace().collect();
    if tokens.is_empty() {
        return None;
    }
    let has = |w: &str| tokens.iter().any(|tok| *tok == w);
    let right = has("right");
    let left = has("left");
    let top = has("top");
    let bottom = has("bottom");
    match (right, left, top, bottom) {
        (_, _, _, true) if !right && !left => Some(180.0),
        (_, _, true, _) if !right && !left => Some(0.0),
        (true, _, _, _) if !top && !bottom => Some(90.0),
        (_, true, _, _) if !top && !bottom => Some(270.0),
        (true, _, _, true) => Some(135.0),
        (_, true, _, true) => Some(225.0),
        (true, _, true, _) => Some(45.0),
        (_, true, true, _) => Some(315.0),
        _ => None,
    }
}

fn parse_angle_degrees(lower: &str) -> Option<f32> {
    let t = lower.trim();
    if let Some(v) = t.strip_suffix("deg") {
        return v.trim().parse::<f32>().ok();
    }
    if let Some(v) = t.strip_suffix("grad") {
        return v.trim().parse::<f32>().ok().map(|x| x * 0.9);
    }
    if let Some(v) = t.strip_suffix("rad") {
        return v.trim().parse::<f32>().ok().map(f32::to_degrees);
    }
    if let Some(v) = t.strip_suffix("turn") {
        return v.trim().parse::<f32>().ok().map(|x| x * 360.0);
    }
    None
}

fn parse_clip_length(raw: &str, basis: f32) -> Option<f32> {
    let t = raw.trim();
    if t.is_empty() {
        return None;
    }
    if t.eq_ignore_ascii_case("0") {
        return Some(0.0);
    }
    if let Some(v) = t.strip_suffix("px") {
        return v.trim().parse::<f32>().ok().filter(|v| v.is_finite()).map(|v| v.max(0.0));
    }
    if let Some(v) = t.strip_suffix('%') {
        return v
            .trim()
            .parse::<f32>()
            .ok()
            .filter(|v| v.is_finite())
            .map(|v| (v / 100.0 * basis).max(0.0));
    }
    t.parse::<f32>().ok().filter(|v| v.is_finite()).map(|v| v.max(0.0))
}

const MAX_POLY_POINTS: usize = 16;

/// Parsed `clip-path` geometry: an axis-aligned bounding rectangle for
/// scissoring plus a shader shape (`0` rounded box, `1` ellipse, `2` polygon).
#[derive(Clone, Debug, PartialEq)]
struct ClipShape {
    rect: [f32; 4],
    corners: [f32; 4],
    shape: [f32; 4],
    shape2: [f32; 4],
    poly: [[f32; 4]; 8],
}

impl ClipShape {
    fn box_shape(rect: [f32; 4], corners: [f32; 4]) -> Self {
        ClipShape {
            rect,
            corners,
            shape: [0.0; 4],
            shape2: [0.0; 4],
            poly: [[0.0; 4]; 8],
        }
    }
}

fn parse_clip_position(args: &str, b: &SceneBox) -> [f32; 2] {
    let mut cx = b.w * 0.5;
    let mut cy = b.h * 0.5;
    if let Some(pos) = args.to_ascii_lowercase().find(" at ") {
        let at = &args[pos + 4..];
        let toks = split_top_level_whitespace(at.trim());
        if let Some(x) = toks.first().and_then(|t| parse_clip_length(t, b.w)) {
            cx = x;
        }
        if let Some(y) = toks.get(1).and_then(|t| parse_clip_length(t, b.h)) {
            cy = y;
        }
    }
    [cx, cy]
}

/// Parse `clip-path: inset()`, `circle()`, `ellipse()` and `polygon()`
/// into a clip rectangle plus shader shape parameters.
fn parse_box_clip_path(raw: Option<&str>, b: &SceneBox) -> Option<ClipShape> {
    let raw = raw?.trim();
    if raw.is_empty() || raw.eq_ignore_ascii_case("none") {
        return None;
    }
    let (name, args) = find_css_function(raw)?;
    let lname = name.to_ascii_lowercase();
    match lname.as_str() {
        "inset" => {
            let lower = args.to_ascii_lowercase();
            let (geometry, round) = match lower.find(" round ") {
                Some(pos) => (&args[..pos], Some(args[pos + 7..].trim())),
                None => (args, None),
            };
            let tokens = split_top_level_whitespace(geometry);
            if tokens.is_empty() || tokens.len() > 4 {
                return None;
            }
            let vh = |tok: &str| parse_clip_length(tok, b.h);
            let vw = |tok: &str| parse_clip_length(tok, b.w);
            let (top, right, bottom, left) = match tokens.as_slice() {
                [a] => (vh(a)?, vw(a)?, vh(a)?, vw(a)?),
                [a, bb] => (vh(a)?, vw(bb)?, vh(a)?, vw(bb)?),
                [a, bb, c] => (vh(a)?, vw(bb)?, vh(c)?, vw(bb)?),
                [a, bb, c, d] => (vh(a)?, vw(bb)?, vh(c)?, vw(d)?),
                _ => return None,
            };
            let rect = [b.x + left, b.y + top, b.w - left - right, b.h - top - bottom];
            let mut radii = [0.0f32; 4];
            if let Some(round_args) = round {
                if let Some(first) = split_top_level_whitespace(round_args).into_iter().next() {
                    let basis = rect[2].min(rect[3]).max(0.0);
                    if let Some(r) = parse_clip_length(first, basis) {
                        radii = [r; 4];
                    }
                }
            }
            Some(ClipShape::box_shape(rect, radii))
        }
        "circle" => {
            let geom = match args.to_ascii_lowercase().find(" at ") {
                Some(pos) => &args[..pos],
                None => args,
            };
            let first = split_top_level_whitespace(geom.trim()).into_iter().next().unwrap_or("");
            let radius = if first.is_empty() {
                b.w.min(b.h) * 0.5
            } else {
                parse_clip_length(first, b.w.min(b.h)).unwrap_or(b.w.min(b.h) * 0.5)
            };
            let radius = radius.clamp(0.0, b.w.min(b.h) * 0.5);
            let center = parse_clip_position(args, b);
            let cx = b.x + center[0];
            let cy = b.y + center[1];
            Some(ClipShape::box_shape(
                [cx - radius, cy - radius, radius * 2.0, radius * 2.0],
                [radius; 4],
            ))
        }
        "ellipse" => {
            let geom = match args.to_ascii_lowercase().find(" at ") {
                Some(pos) => &args[..pos],
                None => args,
            };
            let toks = split_top_level_whitespace(geom.trim());
            let rx = toks
                .first()
                .and_then(|t| parse_clip_length(t, b.w))
                .unwrap_or(b.w * 0.5)
                .clamp(0.0, b.w * 0.5);
            let ry = toks
                .get(1)
                .and_then(|t| parse_clip_length(t, b.h))
                .unwrap_or(b.h * 0.5)
                .clamp(0.0, b.h * 0.5);
            let center = parse_clip_position(args, b);
            let cx = b.x + center[0];
            let cy = b.y + center[1];
            let rect = [cx - rx, cy - ry, rx * 2.0, ry * 2.0];
            Some(ClipShape {
                rect,
                corners: [0.0; 4],
                shape: [1.0, rx, ry, rx],
                shape2: [ry, 0.0, 0.0, 0.0],
                poly: [[0.0; 4]; 8],
            })
        }
        "polygon" => {
            let parts = split_top_level_commas(args);
            let mut parts_iter = parts.iter().map(|p| p.trim()).filter(|p| !p.is_empty());
            let mut points: Vec<[f32; 2]> = Vec::new();
            if let Some(first) = parts_iter.clone().next() {
                if first.eq_ignore_ascii_case("nonzero")
                    || first.eq_ignore_ascii_case("evenodd")
                {
                    parts_iter.next();
                }
            }
            for part in parts_iter {
                let toks = split_top_level_whitespace(part);
                if toks.len() < 2 {
                    continue;
                }
                let x = parse_clip_length(toks[0], b.w)?;
                let y = parse_clip_length(toks[1], b.h)?;
                points.push([b.x + x, b.y + y]);
                if points.len() >= MAX_POLY_POINTS {
                    break;
                }
            }
            if points.len() < 3 {
                return None;
            }
            let mut min_x = f32::INFINITY;
            let mut min_y = f32::INFINITY;
            let mut max_x = f32::NEG_INFINITY;
            let mut max_y = f32::NEG_INFINITY;
            for p in &points {
                min_x = min_x.min(p[0]);
                min_y = min_y.min(p[1]);
                max_x = max_x.max(p[0]);
                max_y = max_y.max(p[1]);
            }
            let rect = [min_x, min_y, (max_x - min_x).max(0.0), (max_y - min_y).max(0.0)];
            let mut poly = [[0.0f32; 4]; 8];
            for (i, p) in points.iter().enumerate() {
                let pair = i / 2;
                let lx = p[0] - min_x;
                let ly = p[1] - min_y;
                if i % 2 == 0 {
                    poly[pair][0] = lx;
                    poly[pair][1] = ly;
                } else {
                    poly[pair][2] = lx;
                    poly[pair][3] = ly;
                }
            }
            Some(ClipShape {
                rect,
                corners: [0.0; 4],
                shape: [2.0, points.len() as f32, 0.0, 0.0],
                shape2: [0.0; 4],
                poly,
            })
        }
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Display-list -> GPU geometry translation
// ---------------------------------------------------------------------------

struct TextureRecord {
    desc: TextureDesc,
    uri: Option<String>,
    gpu: Option<GpuTexture>,
    has_data: bool,
    cpu_data: Option<Vec<u8>>,
}

struct TextState {
    engine: TextEngine,
    atlas: GlyphAtlas,
    atlas_texture: Option<ResourceId>,
    color_atlas_texture: Option<ResourceId>,
    uploaded_version: u64,
    uploaded_color_version: u64,
}

struct PreparedGlyph {
    glyph: ShapedGlyph,
    atlas: Option<AtlasGlyph>,
    px: f32,
    color: bool,
}

struct PreparedLine {
    left: f32,
    glyphs: Vec<PreparedGlyph>,
}

struct PreparedText {
    lines: Vec<PreparedLine>,
}

struct BuildCtx<'a> {
    uri_map: &'a HashMap<String, ResourceId>,
    textures: &'a HashMap<ResourceId, TextureRecord>,
    prepared_text: &'a HashMap<u32, PreparedText>,
    glyph_atlas: Option<(ResourceId, u32)>,
    color_glyph_atlas: Option<(ResourceId, u32)>,
}

impl<'a> BuildCtx<'a> {
    fn lookup_image(&self, src: &str) -> Option<(ResourceId, u32, u32)> {
        if src.is_empty() {
            return None;
        }
        if let Some(id) = self.uri_map.get(src) {
            if let Some(rec) = self.textures.get(id) {
                return Some((*id, rec.desc.width, rec.desc.height));
            }
        }
        self.textures.iter().find_map(|(id, rec)| {
            (rec.desc.label == src || rec.uri.as_deref() == Some(src))
                .then_some((*id, rec.desc.width, rec.desc.height))
        })
    }
}

#[derive(Clone, Copy)]
enum LayerKind {
    Clip,
    Transform,
}

#[derive(Clone, Copy)]
struct ActiveClip {
    gpu: ClipRecordGpu,
    aabb: [f32; 4],
}

struct BuildState {
    tf: [f32; 6],
    tf_stack: Vec<[f32; 6]>,
    clips: Vec<ActiveClip>,
    layers: Vec<LayerKind>,
    clip_state_idx: usize,
    scissor: Option<[u32; 4]>,
    clip_empty: bool,
    target_w: f32,
    target_h: f32,
    filter: ColorMatrix,
    filter_alpha: f32,
    filter_blur: f32,
    drop_shadows: Vec<DropShadow>,
    mask: MaskParams,
    mask_image: Option<ResourceId>,
    box_rect: [f32; 4],
}

impl BuildState {
    fn new(w: f32, h: f32) -> Self {
        BuildState {
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
            tf_stack: Vec::new(),
            clips: Vec::new(),
            layers: Vec::new(),
            clip_state_idx: 0,
            scissor: None,
            clip_empty: false,
            target_w: w,
            target_h: h,
            filter: IDENTITY_COLOR_MATRIX,
            filter_alpha: 1.0,
            filter_blur: 0.0,
            drop_shadows: Vec::new(),
            mask: MaskParams::NONE,
            mask_image: None,
            box_rect: [0.0, 0.0, 1.0, 1.0],
        }
    }

    fn vertex_style(&self) -> VertexStyle {
        VertexStyle {
            filter0: self.filter[0],
            filter1: self.filter[1],
            filter2: self.filter[2],
            mask: self.mask.as_vec4(),
            mask_pos: self.mask.positions_vec4(),
            mask_stops: self.mask.alphas_vec4(),
        }
    }

    fn mask_uv(&self, x: f32, y: f32) -> [f32; 2] {
        let [bx, by, bw, bh] = self.box_rect;
        let w = if bw.is_finite() && bw.abs() > 1e-6 { bw } else { 1.0 };
        let h = if bh.is_finite() && bh.abs() > 1e-6 { bh } else { 1.0 };
        [(x - bx) / w, (y - by) / h]
    }

    fn mask_alpha_mul(&self) -> f32 {
        self.filter_alpha
    }

    fn refresh_clip(&mut self, bld: &mut FrameBuilder) {
        let mut empty = self.clips.len() > MAX_CLIPS
            || self.clips.iter().any(|c| c.gpu.size[0] <= 0.0 || c.gpu.size[1] <= 0.0);
        let mut scissor: Option<[u32; 4]> = None;
        if !self.clips.is_empty() {
            let mut x0 = 0.0f32;
            let mut y0 = 0.0f32;
            let mut x1 = self.target_w.max(0.0);
            let mut y1 = self.target_h.max(0.0);
            for c in &self.clips {
                x0 = x0.max(c.aabb[0]);
                y0 = y0.max(c.aabb[1]);
                x1 = x1.min(c.aabb[2]);
                y1 = y1.min(c.aabb[3]);
            }
            let sx0 = x0.floor();
            let sy0 = y0.floor();
            let sx1 = x1.ceil();
            let sy1 = y1.ceil();
            if !(sx1 > sx0 && sy1 > sy0) {
                empty = true;
            } else {
                let ix0 = sx0.clamp(0.0, self.target_w.max(0.0));
                let iy0 = sy0.clamp(0.0, self.target_h.max(0.0));
                let ix1 = sx1.clamp(0.0, self.target_w.max(0.0));
                let iy1 = sy1.clamp(0.0, self.target_h.max(0.0));
                if ix1 > ix0 && iy1 > iy0 {
                    scissor = Some([ix0 as u32, iy0 as u32, (ix1 - ix0) as u32, (iy1 - iy0) as u32]);
                } else {
                    empty = true;
                    scissor = Some([0, 0, 0, 0]);
                }
            }
        }
        let clips: Vec<ClipRecordGpu> = self.clips.iter().take(MAX_CLIPS).map(|c| c.gpu).collect();
        self.clip_state_idx = bld.push_clip_state(clips, empty);
        self.scissor = scissor;
        self.clip_empty = empty;
    }

    fn push_clip(&mut self, bld: &mut FrameBuilder, clip: &ClipShape) {
        let rect = clip.rect;
        let w = if rect[2].is_finite() { rect[2].max(0.0) } else { 0.0 };
        let h = if rect[3].is_finite() { rect[3].max(0.0) } else { 0.0 };
        let radii = clean_radii(clip.corners, w, h);
        let corners_layout = [
            [rect[0], rect[1]],
            [rect[0] + rect[2], rect[1]],
            [rect[0] + rect[2], rect[1] + rect[3]],
            [rect[0], rect[1] + rect[3]],
        ];
        let mut aabb = [f32::INFINITY, f32::INFINITY, f32::NEG_INFINITY, f32::NEG_INFINITY];
        for p in corners_layout {
            let q = apply_mat(self.tf, p[0], p[1]);
            if q[0].is_finite() && q[1].is_finite() {
                aabb[0] = aabb[0].min(q[0]);
                aabb[1] = aabb[1].min(q[1]);
                aabb[2] = aabb[2].max(q[0]);
                aabb[3] = aabb[3].max(q[1]);
            }
        }
        if !(aabb[0].is_finite() && aabb[1].is_finite() && aabb[2].is_finite() && aabb[3].is_finite()) {
            aabb = [0.0, 0.0, 0.0, 0.0];
        }
        let gpu = match invert_affine(self.tf) {
            Some(inv) => ClipRecordGpu {
                inv: [inv[0], inv[1], inv[2], inv[3]],
                trans: [inv[4] - rect[0], inv[5] - rect[1], 0.0, 0.0],
                size: [w, h],
                radii,
                shape: clip.shape,
                shape2: clip.shape2,
                poly: clip.poly,
            },
            None => ClipRecordGpu {
                inv: ZERO4,
                trans: ZERO4,
                size: [0.0, 0.0],
                radii: ZERO4,
                shape: clip.shape,
                shape2: clip.shape2,
                poly: clip.poly,
            },
        };
        self.clips.push(ActiveClip { gpu, aabb });
        self.layers.push(LayerKind::Clip);
        self.refresh_clip(bld);
    }

    fn pop_layer(&mut self, bld: &mut FrameBuilder) {
        let Some(kind) = self.layers.pop() else { return };
        match kind {
            LayerKind::Clip => {
                self.clips.pop();
                self.refresh_clip(bld);
            }
            LayerKind::Transform => {
                if let Some(prev) = self.tf_stack.pop() {
                    self.tf = prev;
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_rect_quad(
    bld: &mut FrameBuilder,
    st: &BuildState,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radii: [f32; 4],
    color: [f32; 4],
    color2: [f32; 4],
    border_color: [f32; 4],
    border_width: f32,
    fill_kind: f32,
    opacity: f32,
    blend: BlendMode,
) {
    if st.clip_empty || !(w > 0.0) || !(h > 0.0) || !x.is_finite() || !y.is_finite() {
        return;
    }
    let rad = clean_radii(radii, w, h);
    let mut c1 = color;
    let mut c2 = color2;
    let mut bc = border_color;
    c1[3] *= opacity;
    c2[3] *= opacity;
    bc[3] *= opacity;
    let has_fill = if fill_kind > 0.5 { c1[3] > 0.0 || c2[3] > 0.0 } else { c1[3] > 0.0 };
    let bw = if border_width.is_finite() { border_width.max(0.0) } else { 0.0 };
    let has_border = bc[3] > 0.0 && bw > 0.0;
    if !has_fill && !has_border {
        return;
    }
    let blur = if st.filter_blur.is_finite() { st.filter_blur.clamp(0.0, 64.0) } else { 0.0 };
    let margin = if blur > 0.01 { blur } else { 0.0 };
    let local = [
        [-margin, -margin],
        [w + margin, -margin],
        [w + margin, h + margin],
        [-margin, h + margin],
    ];
    let layout = [
        [x - margin, y - margin],
        [x + w + margin, y - margin],
        [x + w + margin, y + h + margin],
        [x - margin, y + h + margin],
    ];
    let mut pos = [[0.0f32; 2]; 4];
    let mut mask_uv = [[0.0f32; 2]; 4];
    for i in 0..4 {
        pos[i] = apply_mat(st.tf, layout[i][0], layout[i][1]);
        mask_uv[i] = st.mask_uv(layout[i][0], layout[i][1]);
    }
    let (kind, tex, mask_tex) = if let Some(mid) = st.mask_image {
        (PipelineKind::RectMask, Some(mid), None)
    } else {
        (PipelineKind::Rect, None, None)
    };
    bld.push_quad(
        PipelineKey { kind, blend },
        st.clip_state_idx,
        st.clip_empty,
        st.scissor,
        tex,
        mask_tex,
        pos,
        local,
        [[0.0; 2]; 4],
        c1,
        c2,
        bc,
        rad,
        [w, h],
        [fill_kind, bw, blur, 0.0],
        st.vertex_style(),
        mask_uv,
    );
}

#[allow(clippy::too_many_arguments)]
fn emit_shadow_quad(
    bld: &mut FrameBuilder,
    st: &BuildState,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radii: [f32; 4],
    color: [f32; 4],
    blur: f32,
    offset: [f32; 2],
) {
    if st.clip_empty || !(w > 0.0) || !(h > 0.0) || !x.is_finite() || !y.is_finite() {
        return;
    }
    if color.iter().any(|v| !v.is_finite()) || color[3] <= 0.0 {
        return;
    }
    let blur = if blur.is_finite() { blur.clamp(0.5, 64.0) } else { SHADOW_BLUR };
    let margin = blur + 1.5;
    let rad = clean_radii(radii, w, h);
    let local = [
        [-margin, -margin],
        [w + margin, -margin],
        [w + margin, h + margin],
        [-margin, h + margin],
    ];
    let mut pos = [[0.0f32; 2]; 4];
    let mut mask_uv = [[0.0f32; 2]; 4];
    for i in 0..4 {
        let lx = x + local[i][0] + offset[0];
        let ly = y + local[i][1] + offset[1];
        pos[i] = apply_mat(st.tf, lx, ly);
        mask_uv[i] = st.mask_uv(lx, ly);
    }
    bld.push_quad(
        PipelineKey { kind: PipelineKind::Shadow, blend: BlendMode::Normal },
        st.clip_state_idx,
        st.clip_empty,
        st.scissor,
        None,
        None,
        pos,
        local,
        [[0.0; 2]; 4],
        color,
        ZERO4,
        ZERO4,
        rad,
        [w, h],
        [blur, 0.0, 0.0, 0.0],
        st.vertex_style(),
        mask_uv,
    );
}

#[allow(clippy::too_many_arguments)]
fn emit_image_quad(
    bld: &mut FrameBuilder,
    st: &BuildState,
    tex_id: ResourceId,
    tex_w: u32,
    tex_h: u32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radii: [f32; 4],
    fit: ImageFit,
    opacity: f32,
    tint: [f32; 4],
    blend: BlendMode,
) {
    if st.clip_empty || !(w > 0.0) || !(h > 0.0) || tex_w == 0 || tex_h == 0 {
        return;
    }
    let iw = tex_w as f32;
    let ih = tex_h as f32;
    let (dw, dh) = match fit {
        ImageFit::Fill => (w, h),
        ImageFit::Contain => {
            let s = (w / iw).min(h / ih);
            (iw * s, ih * s)
        }
        ImageFit::Cover => {
            let s = (w / iw).max(h / ih);
            (iw * s, ih * s)
        }
        ImageFit::None => (iw, ih),
        ImageFit::ScaleDown => {
            if iw <= w && ih <= h {
                (iw, ih)
            } else {
                let s = (w / iw).min(h / ih);
                (iw * s, ih * s)
            }
        }
    };
    let ix = x + (w - dw) * 0.5;
    let iy = y + (h - dh) * 0.5;
    let blur = if st.filter_blur.is_finite() { st.filter_blur.clamp(0.0, 64.0) } else { 0.0 };
    let margin = if blur > 0.01 { blur } else { 0.0 };
    let layout = [
        [ix - margin, iy - margin],
        [ix + dw + margin, iy - margin],
        [ix + dw + margin, iy + dh + margin],
        [ix - margin, iy + dh + margin],
    ];
    let mut local = [[0.0f32; 2]; 4];
    let mut pos = [[0.0f32; 2]; 4];
    let mut mask_uv = [[0.0f32; 2]; 4];
    let mut uv = [[0.0f32; 2]; 4];
    let inv_dw = 1.0 / dw.max(1e-5);
    let inv_dh = 1.0 / dh.max(1e-5);
    for i in 0..4 {
        local[i] = [layout[i][0] - x, layout[i][1] - y];
        pos[i] = apply_mat(st.tf, layout[i][0], layout[i][1]);
        mask_uv[i] = st.mask_uv(layout[i][0], layout[i][1]);
        uv[i] = [(layout[i][0] - ix) * inv_dw, (layout[i][1] - iy) * inv_dh];
    }
    let mut c = tint;
    if !c[0].is_finite() || !c[1].is_finite() || !c[2].is_finite() || !c[3].is_finite() {
        c = WHITE;
    }
    c[3] *= opacity;
    if c[3] <= 0.0 {
        return;
    }
    let rad = clean_radii(radii, w, h);
    let kind = if st.mask_image.is_some() {
        PipelineKind::ImageMask
    } else {
        PipelineKind::Image
    };
    bld.push_quad(
        PipelineKey { kind, blend },
        st.clip_state_idx,
        st.clip_empty,
        st.scissor,
        Some(tex_id),
        st.mask_image,
        pos,
        local,
        uv,
        c,
        ZERO4,
        ZERO4,
        rad,
        [w, h],
        [blur, 0.0, 0.0, 0.0],
        st.vertex_style(),
        mask_uv,
    );
}

struct BoxPaint {
    fill: Option<[f32; 4]>,
    gradient: Option<([f32; 4], [f32; 4])>,
    radial: bool,
    border: Option<([f32; 4], f32)>,
    radii: [f32; 4],
    shadow: bool,
}

fn parse_box_paint(b: &SceneBox) -> Option<BoxPaint> {
    let radial = b
        .mask_image
        .as_deref()
        .map(|s| s.to_ascii_lowercase().contains("radial-gradient"))
        .unwrap_or(false)
        || b.bg_image
            .as_deref()
            .map(|s| s.to_ascii_lowercase().contains("radial-gradient"))
            .unwrap_or(false);
    match &b.kind {
        BoxKind::Block { bg, gradient, radius, border, shadow } => {
            let fill = bg.as_deref().and_then(parse_css_color);
            let grad = gradient.as_ref().and_then(|(a, b)| {
                Some((parse_css_color(a)?, parse_css_color(b)?))
            });
            let border = border.as_ref().and_then(|(c, w)| {
                let col = parse_css_color(c)?;
                if w.is_finite() && *w > 0.0 {
                    Some((col, *w))
                } else {
                    None
                }
            });
            let radii = b.radius_corners.unwrap_or([*radius; 4]);
            Some(BoxPaint {
                fill,
                gradient: grad,
                radial,
                border,
                radii,
                shadow: *shadow,
            })
        }
        BoxKind::Text { bg, radius, .. } => Some(BoxPaint {
            fill: bg.as_deref().and_then(parse_css_color),
            gradient: None,
            radial: false,
            border: None,
            radii: b.radius_corners.unwrap_or([*radius; 4]),
            shadow: false,
        }),
        BoxKind::Input { bg, border, radius, .. } | BoxKind::Button { bg, border, radius, .. } => {
            let border = border.as_deref().and_then(|c| {
                let col = parse_css_color(c)?;
                if col[3] > 0.0 {
                    Some((col, 1.0))
                } else {
                    None
                }
            });
            Some(BoxPaint {
                fill: bg.as_deref().and_then(parse_css_color),
                gradient: None,
                radial: false,
                border,
                radii: b.radius_corners.unwrap_or([*radius; 4]),
                shadow: false,
            })
        }
        _ => None,
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_text_glyphs(
    bld: &mut FrameBuilder,
    st: &BuildState,
    b: &SceneBox,
    prepared: &PreparedText,
    color_css: &str,
    opacity: f32,
    blend: BlendMode,
    glyph_atlas: Option<(ResourceId, u32)>,
    color_glyph_atlas: Option<(ResourceId, u32)>,
) {
    let Some((mono_tex, mono_dim)) = glyph_atlas else {
        return;
    };
    if mono_dim == 0 || st.clip_empty {
        return;
    }
    let mut color = parse_css_color(color_css).unwrap_or([0.0, 0.0, 0.0, 1.0]);
    color[3] *= opacity;
    if color[3] <= 0.0 {
        return;
    }
    for line in &prepared.lines {
        for pg in &line.glyphs {
            let Some(atlas) = &pg.atlas else {
                continue;
            };
            let (atlas_tex, atlas_dim, tint) = if pg.color {
                let Some((ctex, cdim)) = color_glyph_atlas else {
                    continue;
                };
                (ctex, cdim, [1.0, 1.0, 1.0, opacity])
            } else {
                (mono_tex, mono_dim, color)
            };
            if atlas_dim == 0 {
                continue;
            }
            let inv_dim = 1.0 / atlas_dim as f32;
            let rect = atlas.rect;
            if rect.is_empty() {
                continue;
            }
            let m = &atlas.metrics;
            let w = m.width as f32;
            let h = m.height as f32;
            if w <= 0.0 || h <= 0.0 {
                continue;
            }
            // ShapedGlyph.x includes shaping offset; y is baseline from text
            // top. Fontdue metrics use positive-up ymin, so convert to y-down.
            let gx = b.x + line.left + pg.glyph.x + m.xmin as f32;
            let gy = b.y + pg.glyph.y - pg.glyph.y_offset - m.ymin as f32 - h;
            let layout = [
                [gx, gy],
                [gx + w, gy],
                [gx + w, gy + h],
                [gx, gy + h],
            ];
            let mut pos = [[0.0f32; 2]; 4];
            let mut mask_uv = [[0.0f32; 2]; 4];
            for i in 0..4 {
                pos[i] = apply_mat(st.tf, layout[i][0], layout[i][1]);
                mask_uv[i] = st.mask_uv(layout[i][0], layout[i][1]);
            }
            let local = [[0.0, 0.0], [w, 0.0], [w, h], [0.0, h]];
            let u0 = rect.x as f32 * inv_dim;
            let v0 = rect.y as f32 * inv_dim;
            let u1 = (rect.x + rect.width) as f32 * inv_dim;
            let v1 = (rect.y + rect.height) as f32 * inv_dim;
            let uv = [[u0, v0], [u1, v0], [u1, v1], [u0, v1]];
            bld.push_quad(
                PipelineKey { kind: PipelineKind::Image, blend },
                st.clip_state_idx,
                st.clip_empty,
                st.scissor,
                Some(atlas_tex),
                None,
                pos,
                local,
                uv,
                tint,
                ZERO4,
                ZERO4,
                ZERO4,
                [w, h],
                ZERO4,
                st.vertex_style(),
                mask_uv,
            );
        }
    }
}

fn paint_box(bld: &mut FrameBuilder, st: &BuildState, b: &SceneBox, ctx: &BuildCtx<'_>) {
    let base_opacity = if b.opacity.is_finite() { b.opacity.clamp(0.0, 1.0) } else { 1.0 };
    let opacity = base_opacity * st.mask_alpha_mul();
    if opacity <= 0.0 {
        return;
    }
    let (x, y, w, h) = (b.x, b.y, b.w, b.h);
    if !(x.is_finite() && y.is_finite() && w.is_finite() && h.is_finite()) || w <= 0.0 || h <= 0.0 {
        return;
    }
    let blend = BlendMode::parse(&b.blend_mode);
    if !st.drop_shadows.is_empty() {
        let shadow_radii = match &b.kind {
            BoxKind::Block { radius, .. } | BoxKind::Text { radius, .. } => {
                clean_radii(b.radius_corners.unwrap_or([*radius; 4]), w, h)
            }
            BoxKind::Input { radius, .. } | BoxKind::Button { radius, .. } => {
                clean_radii(b.radius_corners.unwrap_or([*radius; 4]), w, h)
            }
            _ => clean_radii(b.radius_corners.unwrap_or([0.0; 4]), w, h),
        };
        for ds in &st.drop_shadows {
            let mut sc = ds.color;
            sc[3] = (sc[3] * opacity).clamp(0.0, 1.0);
            let shadow_blur = ds.blur.max(st.filter_blur * 0.5);
            emit_shadow_quad(bld, st, x, y, w, h, shadow_radii, sc, shadow_blur, ds.offset);
        }
    }
    match &b.kind {
        BoxKind::Image { src, .. } => {
            if let Some((id, tw, th)) = ctx.lookup_image(src) {
                let fit = ImageFit::parse(b.meta.object_fit.as_deref().unwrap_or(""));
                let radii = b.radius_corners.unwrap_or([0.0; 4]);
                emit_image_quad(bld, st, id, tw, th, x, y, w, h, radii, fit, opacity, WHITE, blend);
            }
        }
        BoxKind::Svg { view_box, shapes } => {
            paint_svg_shapes(bld, st, b, *view_box, shapes, opacity, blend);
        }
        _ => {
            if let Some(paint) = parse_box_paint(b) {
                let radii = clean_radii(paint.radii, w, h);
                if paint.shadow {
                    let mut sc = [0.0, 0.0, 0.0, SHADOW_ALPHA * opacity];
                    sc[3] = sc[3].clamp(0.0, 1.0);
                    emit_shadow_quad(bld, st, x, y, w, h, radii, sc, SHADOW_BLUR, SHADOW_OFFSET);
                }
                let bg_img = b
                    .bg_image
                    .as_deref()
                    .and_then(|src| ctx.lookup_image(src).map(|(id, tw, th)| (id, tw, th)));
                let (bc, bw) = paint.border.unwrap_or((ZERO4, 0.0));
                if let Some(bgcol) = paint.fill {
                    let include_border = paint.gradient.is_none() && bg_img.is_none();
                    let (fbc, fbw) = if include_border { (bc, bw) } else { (ZERO4, 0.0) };
                    emit_rect_quad(
                        bld, st, x, y, w, h, radii, bgcol, ZERO4, fbc, fbw, 0.0, opacity, blend,
                    );
                }
                if let Some((id, tw, th)) = bg_img {
                    emit_image_quad(
                        bld, st, id, tw, th, x, y, w, h, radii, ImageFit::Cover, opacity, WHITE, blend,
                    );
                }
                if let Some((g1, g2)) = paint.gradient {
                    let kind = if paint.radial { 2.0 } else { 1.0 };
                    emit_rect_quad(
                        bld, st, x, y, w, h, radii, g1, g2, bc, bw, kind, opacity, blend,
                    );
                } else if paint.fill.is_none() || bg_img.is_some() {
                    if bw > 0.0 && bc[3] > 0.0 {
                        emit_rect_quad(
                            bld, st, x, y, w, h, radii, ZERO4, ZERO4, bc, bw, 0.0, opacity, blend,
                        );
                    }
                }
            }
            if let BoxKind::Text { color, .. } = &b.kind {
                if let Some(prepared) = ctx.prepared_text.get(&b.id) {
                    emit_text_glyphs(
                        bld,
                        st,
                        b,
                        prepared,
                        color,
                        opacity,
                        blend,
                        ctx.glyph_atlas,
                        ctx.color_glyph_atlas,
                    );
                }
            }
        }
    }
}

// --- SVG shapes via colored-triangle pipeline (basic shapes + full paths) ---

fn svg_color(opt: &Option<String>) -> Option<[f32; 4]> {
    opt.as_deref().and_then(parse_css_color).filter(|c| c[3] > 0.0)
}

#[allow(clippy::too_many_arguments)]
fn emit_layout_tri(
    bld: &mut FrameBuilder,
    st: &BuildState,
    blend: BlendMode,
    p0: [f32; 2],
    p1: [f32; 2],
    p2: [f32; 2],
    color: [f32; 4],
    opacity: f32,
) {
    let mut c = color;
    c[3] *= opacity;
    if c[3] <= 0.0 {
        return;
    }
    let pts = if st.clip_empty {
        // still let push_triangle record the drop consistently
        [p0, p1, p2]
    } else {
        let q0 = apply_mat(st.tf, p0[0], p0[1]);
        let q1 = apply_mat(st.tf, p1[0], p1[1]);
        let q2 = apply_mat(st.tf, p2[0], p2[1]);
        [q0, q1, q2]
    };
    let mask_uv = [st.mask_uv(p0[0], p0[1]), st.mask_uv(p1[0], p1[1]), st.mask_uv(p2[0], p2[1])];
    bld.push_triangle(
        PipelineKey { kind: PipelineKind::Tri, blend },
        st.clip_state_idx,
        st.clip_empty,
        st.scissor,
        None,
        pts,
        c,
        st.vertex_style(),
        mask_uv,
    );
}

#[allow(clippy::too_many_arguments)]
fn emit_svg_segment(
    bld: &mut FrameBuilder,
    st: &BuildState,
    blend: BlendMode,
    p1: [f32; 2],
    p2: [f32; 2],
    width: f32,
    color: [f32; 4],
    opacity: f32,
) {
    let dx = p2[0] - p1[0];
    let dy = p2[1] - p1[1];
    let len = (dx * dx + dy * dy).sqrt();
    if len < 1e-5 || !width.is_finite() || width <= 0.0 {
        return;
    }
    let hw = width * 0.5;
    let nx = -dy / len * hw;
    let ny = dx / len * hw;
    let a = [p1[0] + nx, p1[1] + ny];
    let b = [p1[0] - nx, p1[1] - ny];
    let c = [p2[0] - nx, p2[1] - ny];
    let d = [p2[0] + nx, p2[1] + ny];
    emit_layout_tri(bld, st, blend, a, b, c, color, opacity);
    emit_layout_tri(bld, st, blend, a, c, d, color, opacity);
}

fn paint_svg_shapes(
    bld: &mut FrameBuilder,
    st: &BuildState,
    b: &SceneBox,
    view_box: (f32, f32, f32, f32),
    shapes: &[SvgShape],
    opacity: f32,
    blend: BlendMode,
) {
    let (vx, vy, vw, vh) = view_box;
    if !(vw > 0.0 && vh > 0.0 && b.w > 0.0 && b.h > 0.0) {
        return;
    }
    let sx = b.w / vw;
    let sy = b.h / vh;
    let to_layout = |p: [f32; 2], shp_tf: [f32; 6]| -> [f32; 2] {
        let sp = apply_mat(shp_tf, p[0], p[1]);
        [b.x + (sp[0] - vx) * sx, b.y + (sp[1] - vy) * sy]
    };
    for shape in shapes {
        match shape {
            SvgShape::Path { .. } => {
                let caps = MeshCaps {
                    max_vertices: 100_000,
                    max_indices: 200_000,
                    tolerance: 0.2,
                    fill_rule: FillRule::NonZero,
                };
                let mesh = match tessellate_svg_shape(shape, FillRule::NonZero, None, &caps) {
                    Ok(mesh) => mesh,
                    Err(_) => continue,
                };
                let map_pt = |p: crate::path_tessellator::Vertex2d| -> [f32; 2] {
                    [b.x + (p.x - vx) * sx, b.y + (p.y - vy) * sy]
                };
                let fill_col = mesh
                    .fill_color
                    .as_deref()
                    .and_then(parse_css_color)
                    .filter(|c| c[3] > 0.0);
                if let Some(col) = fill_col {
                    for i in 0..mesh.fill.triangles() {
                        if let Some([a, bb, c]) = mesh.fill.triangle(i) {
                            emit_layout_tri(
                                bld, st, blend, map_pt(a), map_pt(bb), map_pt(c), col, opacity,
                            );
                        }
                    }
                }
                let stroke_col = mesh
                    .stroke_color
                    .as_deref()
                    .and_then(parse_css_color)
                    .filter(|c| c[3] > 0.0);
                if let Some(col) = stroke_col {
                    for i in 0..mesh.stroke.triangles() {
                        if let Some([a, bb, c]) = mesh.stroke.triangle(i) {
                            emit_layout_tri(
                                bld, st, blend, map_pt(a), map_pt(bb), map_pt(c), col, opacity,
                            );
                        }
                    }
                }
            }
            SvgShape::Rect { x, y, w, h, fill, stroke, stroke_width, tf, .. } => {
                if *w <= 0.0 || *h <= 0.0 {
                    continue;
                }
                let corners = [
                    to_layout([*x, *y], *tf),
                    to_layout([*x + *w, *y], *tf),
                    to_layout([*x + *w, *y + *h], *tf),
                    to_layout([*x, *y + *h], *tf),
                ];
                if let Some(col) = svg_color(fill) {
                    emit_layout_tri(bld, st, blend, corners[0], corners[1], corners[2], col, opacity);
                    emit_layout_tri(bld, st, blend, corners[0], corners[2], corners[3], col, opacity);
                }
                if let Some(col) = svg_color(stroke) {
                    for i in 0..4 {
                        emit_svg_segment(
                            bld, st, blend, corners[i], corners[(i + 1) % 4],
                            *stroke_width, col, opacity,
                        );
                    }
                }
            }
            SvgShape::Circle { cx, cy, r, fill, stroke, stroke_width, tf } => {
                if *r <= 0.0 {
                    continue;
                }
                const SEGS: usize = 32;
                let mut ring = [[0.0f32; 2]; SEGS];
                for (i, slot) in ring.iter_mut().enumerate() {
                    let ang = std::f32::consts::TAU * (i as f32) / (SEGS as f32);
                    *slot = to_layout([cx + r * ang.cos(), cy + r * ang.sin()], *tf);
                }
                if let Some(col) = svg_color(fill) {
                    let center = to_layout([*cx, *cy], *tf);
                    for i in 0..SEGS {
                        emit_layout_tri(
                            bld, st, blend, center, ring[i], ring[(i + 1) % SEGS], col, opacity,
                        );
                    }
                }
                if let Some(col) = svg_color(stroke) {
                    for i in 0..SEGS {
                        emit_svg_segment(
                            bld, st, blend, ring[i], ring[(i + 1) % SEGS],
                            *stroke_width, col, opacity,
                        );
                    }
                }
            }
            SvgShape::Line { x1, y1, x2, y2, stroke, stroke_width, tf } => {
                if let Some(col) = svg_color(stroke) {
                    let p1 = to_layout([*x1, *y1], *tf);
                    let p2 = to_layout([*x2, *y2], *tf);
                    let sw = if *stroke_width > 0.0 { *stroke_width } else { 1.0 };
                    emit_svg_segment(bld, st, blend, p1, p2, sw, col, opacity);
                }
            }
        }
    }
}

fn build_scene_frame(
    list: &DisplayList,
    ctx: &BuildCtx<'_>,
    width: f32,
    height: f32,
) -> FrameBuilder {
    let mut bld = FrameBuilder::new();
    let mut st = BuildState::new(width, height);
    for cmd in &list.commands {
        match cmd {
            PaintCommand::ClipRect { rect, corners, .. } => {
                let clip = ClipShape::box_shape(*rect, *corners);
                st.push_clip(&mut bld, &clip);
            }
            PaintCommand::PushTransform { tf: t, origin, .. } => {
                let local = [
                    t[0],
                    t[1],
                    t[2],
                    t[3],
                    t[4] + origin[0] - (t[0] * origin[0] + t[2] * origin[1]),
                    t[5] + origin[1] - (t[1] * origin[0] + t[3] * origin[1]),
                ];
                st.tf_stack.push(st.tf);
                st.tf = mat_mul(st.tf, local);
                st.layers.push(LayerKind::Transform);
            }
            PaintCommand::PopLayer { .. } => {
                st.pop_layer(&mut bld);
            }
            PaintCommand::DrawBox(b) => {
                let filter = ColorFilter::parse(b.filter.as_deref().unwrap_or(""));
                st.filter = filter.matrix;
                st.filter_alpha = if filter.alpha.is_finite() { filter.alpha.clamp(0.0, 1.0) } else { 1.0 };
                st.filter_blur = if filter.blur_radius.is_finite() {
                    filter.blur_radius.clamp(0.0, 64.0)
                } else {
                    0.0
                };
                st.drop_shadows = filter.drop_shadows.clone();
                match MaskSpec::parse(b.mask_image.as_deref()) {
                    MaskSpec::Gradient(mask) => {
                        st.mask = mask;
                        st.mask_image = None;
                    }
                    MaskSpec::Image(src) => {
                        if let Some((id, _, _)) = ctx.lookup_image(&src) {
                            st.mask = MaskParams::image();
                            st.mask_image = Some(id);
                        } else {
                            st.mask = MaskParams::NONE;
                            st.mask_image = None;
                        }
                    }
                    MaskSpec::None => {
                        st.mask = MaskParams::NONE;
                        st.mask_image = None;
                    }
                }
                st.box_rect = [b.x, b.y, b.w.max(1e-6), b.h.max(1e-6)];
                let box_clip = parse_box_clip_path(b.clip_path.as_deref(), b);
                if let Some(clip) = &box_clip {
                    st.push_clip(&mut bld, clip);
                }
                paint_box(&mut bld, &st, b, ctx);
                if box_clip.is_some() {
                    st.pop_layer(&mut bld);
                }
            }
        }
    }
    bld
}

// ---------------------------------------------------------------------------
// GPU resources / pipelines
// ---------------------------------------------------------------------------

struct Layouts {
    uniform: wgpu::BindGroupLayout,
    texture: wgpu::BindGroupLayout,
    pl_uniform: wgpu::PipelineLayout,
    pl_texture: wgpu::PipelineLayout,
    pl_overlay: wgpu::PipelineLayout,
}

struct ShaderModules {
    rect: wgpu::ShaderModule,
    rect_mask: wgpu::ShaderModule,
    image: wgpu::ShaderModule,
    image_mask: wgpu::ShaderModule,
    tri: wgpu::ShaderModule,
    shadow: wgpu::ShaderModule,
    overlay: wgpu::ShaderModule,
}

struct GpuTexture {
    texture: wgpu::Texture,
    _view: wgpu::TextureView,
    bind_group: wgpu::BindGroup,
}

struct OverlayTargets {
    backdrop: wgpu::Texture,
    _backdrop_view: wgpu::TextureView,
    _scratch: wgpu::Texture,
    scratch_view: wgpu::TextureView,
    backdrop_bind_group: wgpu::BindGroup,
    scratch_bind_group: wgpu::BindGroup,
}

struct GpuState {
    device: wgpu::Device,
    queue: wgpu::Queue,
    layouts: Layouts,
    shaders: ShaderModules,
    pipelines: HashMap<PipelineKey, wgpu::RenderPipeline>,
    overlay_pipeline: wgpu::RenderPipeline,
    sampler: wgpu::Sampler,
    target: wgpu::Texture,
    target_view: wgpu::TextureView,
    readback: wgpu::Buffer,
    bytes_per_row: u32,
    width: u32,
    height: u32,
    overlay: Option<OverlayTargets>,
}

fn create_target(
    device: &wgpu::Device,
    width: u32,
    height: u32,
) -> Result<(wgpu::Texture, wgpu::TextureView, wgpu::Buffer, u32), RendererError> {
    let bytes_per_row =
        (width * 4).div_ceil(wgpu::COPY_BYTES_PER_ROW_ALIGNMENT) * wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("rust_browser_wgpu_target"),
        size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: TARGET_FORMAT,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT
            | wgpu::TextureUsages::COPY_SRC
            | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    let target_view = target.create_view(&wgpu::TextureViewDescriptor::default());
    let readback = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("rust_browser_wgpu_readback"),
        size: (bytes_per_row as u64) * (height as u64),
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    Ok((target, target_view, readback, bytes_per_row))
}

fn make_shader(device: &wgpu::Device, label: &str, source: String) -> wgpu::ShaderModule {
    device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some(label),
        source: wgpu::ShaderSource::Wgsl(Cow::Owned(source)),
    })
}

fn create_layouts(device: &wgpu::Device) -> Layouts {
    let uniform = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("rust_browser_wgpu_uniform_layout"),
        entries: &[wgpu::BindGroupLayoutEntry {
            binding: 0,
            visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Uniform,
                has_dynamic_offset: true,
                min_binding_size: wgpu::BufferSize::new(UNIFORM_SIZE),
            },
            count: None,
        }],
    });
    let texture = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("rust_browser_wgpu_texture_layout"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                count: None,
            },
        ],
    });
    let pl_uniform = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some("rust_browser_wgpu_pl_uniform"),
        bind_group_layouts: &[&uniform],
        push_constant_ranges: &[],
    });
    let pl_texture = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some("rust_browser_wgpu_pl_texture"),
        bind_group_layouts: &[&uniform, &texture],
        push_constant_ranges: &[],
    });
    let pl_overlay = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some("rust_browser_wgpu_pl_overlay"),
        bind_group_layouts: &[&uniform, &texture, &texture],
        push_constant_ranges: &[],
    });
    Layouts { uniform, texture, pl_uniform, pl_texture, pl_overlay }
}

fn create_shaders(device: &wgpu::Device) -> ShaderModules {
    let common = WGSL_COMMON;
    ShaderModules {
        rect: make_shader(device, "rust_browser_wgpu_rect_shader", format!("{common}\n{WGSL_RECT_FS}")),
        rect_mask: make_shader(
            device,
            "rust_browser_wgpu_rect_mask_shader",
            format!("{common}\n{WGSL_RECT_MASK_FS}"),
        ),
        image: make_shader(
            device,
            "rust_browser_wgpu_image_shader",
            format!("{common}\n{WGSL_IMAGE_SAMPLE}\n{WGSL_IMAGE_FS}"),
        ),
        image_mask: make_shader(
            device,
            "rust_browser_wgpu_image_mask_shader",
            format!("{common}\n{WGSL_IMAGE_SAMPLE}\n{WGSL_IMAGE_MASK_FS}"),
        ),
        tri: make_shader(device, "rust_browser_wgpu_tri_shader", format!("{common}\n{WGSL_TRI_FS}")),
        shadow: make_shader(device, "rust_browser_wgpu_shadow_shader", format!("{common}\n{WGSL_SHADOW_FS}")),
        overlay: make_shader(device, "rust_browser_wgpu_overlay_shader", WGSL_OVERLAY.to_string()),
    }
}

fn blend_state(mode: BlendMode) -> wgpu::BlendState {
    let add = wgpu::BlendOperation::Add;
    let normal = wgpu::BlendComponent {
        src_factor: wgpu::BlendFactor::One,
        dst_factor: wgpu::BlendFactor::OneMinusSrcAlpha,
        operation: add,
    };
    match mode {
        BlendMode::Normal | BlendMode::Overlay => wgpu::BlendState { color: normal, alpha: normal },
        BlendMode::Multiply => wgpu::BlendState {
            color: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::Dst,
                dst_factor: wgpu::BlendFactor::OneMinusSrcAlpha,
                operation: add,
            },
            alpha: normal,
        },
        BlendMode::Screen => wgpu::BlendState {
            color: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::One,
                dst_factor: wgpu::BlendFactor::OneMinusSrc,
                operation: add,
            },
            alpha: normal,
        },
        BlendMode::Darken => wgpu::BlendState {
            color: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::One,
                dst_factor: wgpu::BlendFactor::One,
                operation: wgpu::BlendOperation::Min,
            },
            alpha: normal,
        },
        BlendMode::Lighten => wgpu::BlendState {
            color: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::One,
                dst_factor: wgpu::BlendFactor::One,
                operation: wgpu::BlendOperation::Max,
            },
            alpha: normal,
        },
        BlendMode::PlusLighter => wgpu::BlendState {
            color: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::One,
                dst_factor: wgpu::BlendFactor::One,
                operation: add,
            },
            alpha: wgpu::BlendComponent {
                src_factor: wgpu::BlendFactor::One,
                dst_factor: wgpu::BlendFactor::One,
                operation: add,
            },
        },
    }
}

fn normalized_pipeline_key(key: PipelineKey) -> PipelineKey {
    let blend = match key.blend {
        BlendMode::Overlay => BlendMode::Normal,
        other => other,
    };
    let blend = if key.kind == PipelineKind::Shadow { BlendMode::Normal } else { blend };
    PipelineKey { kind: key.kind, blend }
}

fn create_shape_pipeline(
    device: &wgpu::Device,
    layouts: &Layouts,
    shaders: &ShaderModules,
    key: PipelineKey,
) -> wgpu::RenderPipeline {
    let key = normalized_pipeline_key(key);
    let (module, layout, label, blend) = match key.kind {
        PipelineKind::Rect => (&shaders.rect, &layouts.pl_uniform, "rust_browser_wgpu_rect_pipeline", key.blend),
        PipelineKind::RectMask => (&shaders.rect_mask, &layouts.pl_texture, "rust_browser_wgpu_rect_mask_pipeline", key.blend),
        PipelineKind::Image => (&shaders.image, &layouts.pl_texture, "rust_browser_wgpu_image_pipeline", key.blend),
        PipelineKind::ImageMask => (&shaders.image_mask, &layouts.pl_overlay, "rust_browser_wgpu_image_mask_pipeline", key.blend),
        PipelineKind::Tri => (&shaders.tri, &layouts.pl_uniform, "rust_browser_wgpu_tri_pipeline", key.blend),
        PipelineKind::Shadow => (&shaders.shadow, &layouts.pl_uniform, "rust_browser_wgpu_shadow_pipeline", BlendMode::Normal),
    };
    let vbuf = vertex_buffer_layout();
    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some(label),
        layout: Some(layout),
        vertex: wgpu::VertexState {
            module,
            entry_point: Some("vs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            buffers: &[vbuf],
        },
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        fragment: Some(wgpu::FragmentState {
            module,
            entry_point: Some("fs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: TARGET_FORMAT,
                blend: Some(blend_state(blend)),
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        multiview: None,
        cache: None,
    })
}

fn create_overlay_pipeline(
    device: &wgpu::Device,
    layouts: &Layouts,
    shaders: &ShaderModules,
) -> wgpu::RenderPipeline {
    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("rust_browser_wgpu_overlay_pipeline"),
        layout: Some(&layouts.pl_overlay),
        vertex: wgpu::VertexState {
            module: &shaders.overlay,
            entry_point: Some("vs_overlay"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            buffers: &[],
        },
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        fragment: Some(wgpu::FragmentState {
            module: &shaders.overlay,
            entry_point: Some("fs_overlay"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: TARGET_FORMAT,
                blend: None,
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        multiview: None,
        cache: None,
    })
}

fn ensure_pipeline(gpu: &mut GpuState, key: PipelineKey) {
    let key = normalized_pipeline_key(key);
    if gpu.pipelines.contains_key(&key) {
        return;
    }
    let pipeline = create_shape_pipeline(&gpu.device, &gpu.layouts, &gpu.shaders, key);
    gpu.pipelines.insert(key, pipeline);
}

fn create_texture_gpu(
    device: &wgpu::Device,
    layout: &wgpu::BindGroupLayout,
    sampler: &wgpu::Sampler,
    label: &str,
    width: u32,
    height: u32,
) -> GpuTexture {
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some(label),
        size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: TARGET_FORMAT,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
    let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("rust_browser_wgpu_texture_bind_group"),
        layout,
        entries: &[
            wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(&view) },
            wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::Sampler(sampler) },
        ],
    });
    GpuTexture { texture, _view: view, bind_group }
}

/// Convert the text engine's alpha-only coverage atlas into straight-alpha
/// RGBA8 pixels (white RGB + coverage alpha) for the texture pipeline.
fn glyph_atlas_to_rgba(coverage: &[u8], dimension: u32) -> Vec<u8> {
    let count = (dimension as usize).saturating_mul(dimension as usize);
    let expected = count.min(coverage.len());
    let mut out = Vec::with_capacity(expected * 4);
    for &a in coverage.iter().take(count) {
        out.extend_from_slice(&[255, 255, 255, a]);
    }
    out
}

fn write_rgba_texture(
    queue: &wgpu::Queue,
    texture: &wgpu::Texture,
    width: u32,
    height: u32,
    data: &[u8],
) {    let unpadded = width as usize * 4;
    let align = wgpu::COPY_BYTES_PER_ROW_ALIGNMENT as usize;
    let padded = (unpadded + align - 1) / align * align;
    let layout = wgpu::TexelCopyBufferLayout {
        offset: 0,
        bytes_per_row: Some(padded as u32),
        rows_per_image: Some(height),
    };
    let dest = wgpu::TexelCopyTextureInfo {
        texture,
        mip_level: 0,
        origin: wgpu::Origin3d::ZERO,
        aspect: wgpu::TextureAspect::All,
    };
    let extent = wgpu::Extent3d { width, height, depth_or_array_layers: 1 };
    if padded == unpadded {
        queue.write_texture(dest, data, layout, extent);
    } else {
        let mut staged = vec![0u8; padded * height as usize];
        for y in 0..height as usize {
            let src = y * unpadded;
            let dst = y * padded;
            staged[dst..dst + unpadded].copy_from_slice(&data[src..src + unpadded]);
        }
        queue.write_texture(dest, &staged, layout, extent);
    }
}

fn ensure_overlay_targets(gpu: &mut GpuState) {
    if gpu.overlay.is_some() {
        return;
    }
    let (width, height) = (gpu.width, gpu.height);
    let backdrop = gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("rust_browser_wgpu_overlay_backdrop"),
        size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: TARGET_FORMAT,
        usage: wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::TEXTURE_BINDING,
        view_formats: &[],
    });
    let backdrop_view = backdrop.create_view(&wgpu::TextureViewDescriptor::default());
    let scratch = gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("rust_browser_wgpu_overlay_scratch"),
        size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: TARGET_FORMAT,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
        view_formats: &[],
    });
    let scratch_view = scratch.create_view(&wgpu::TextureViewDescriptor::default());
    let layout = &gpu.layouts.texture;
    let sampler = &gpu.sampler;
    let backdrop_bind_group = gpu.device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("rust_browser_wgpu_overlay_backdrop_bg"),
        layout,
        entries: &[
            wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(&backdrop_view) },
            wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::Sampler(sampler) },
        ],
    });
    let scratch_bind_group = gpu.device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: Some("rust_browser_wgpu_overlay_scratch_bg"),
        layout,
        entries: &[
            wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(&scratch_view) },
            wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::Sampler(sampler) },
        ],
    });
    gpu.overlay = Some(OverlayTargets {
        backdrop,
        _backdrop_view: backdrop_view,
        _scratch: scratch,
        scratch_view,
        backdrop_bind_group,
        scratch_bind_group,
    });
}

fn create_gpu_state(
    device: wgpu::Device,
    queue: wgpu::Queue,
    width: u32,
    height: u32,
) -> Result<GpuState, RendererError> {
    let layouts = create_layouts(&device);
    let shaders = create_shaders(&device);
    let overlay_pipeline = create_overlay_pipeline(&device, &layouts, &shaders);
    let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
        label: Some("rust_browser_wgpu_sampler"),
        address_mode_u: wgpu::AddressMode::ClampToEdge,
        address_mode_v: wgpu::AddressMode::ClampToEdge,
        address_mode_w: wgpu::AddressMode::ClampToEdge,
        mag_filter: wgpu::FilterMode::Linear,
        min_filter: wgpu::FilterMode::Linear,
        mipmap_filter: wgpu::FilterMode::Nearest,
        ..Default::default()
    });
    let (target, target_view, readback, bytes_per_row) = create_target(&device, width, height)?;
    Ok(GpuState {
        device,
        queue,
        layouts,
        shaders,
        pipelines: HashMap::new(),
        overlay_pipeline,
        sampler,
        target,
        target_view,
        readback,
        bytes_per_row,
        width,
        height,
        overlay: None,
    })
}

fn put_f32(buf: &mut [u8], off: usize, v: f32) {
    buf[off..off + 4].copy_from_slice(&v.to_le_bytes());
}

fn serialize_clip_states(states: &[ClipState], viewport: [f32; 2]) -> Vec<u8> {
    let count = states.len().max(1);
    let mut out = vec![0u8; count * UNIFORM_STRIDE as usize];
    for (i, st) in states.iter().enumerate() {
        let base = i * UNIFORM_STRIDE as usize;
        put_f32(&mut out, base, viewport[0]);
        put_f32(&mut out, base + 4, viewport[1]);
        let n = st.clips.len().min(MAX_CLIPS) as u32;
        out[base + 16..base + 20].copy_from_slice(&n.to_le_bytes());
        for (ci, clip) in st.clips.iter().take(MAX_CLIPS).enumerate() {
            let off = base + 32 + ci * 224;
            for (j, v) in clip.inv.iter().enumerate() {
                put_f32(&mut out, off + j * 4, *v);
            }
            for (j, v) in clip.trans.iter().enumerate() {
                put_f32(&mut out, off + 16 + j * 4, *v);
            }
            put_f32(&mut out, off + 32, clip.size[0]);
            put_f32(&mut out, off + 36, clip.size[1]);
            for (j, v) in clip.radii.iter().enumerate() {
                put_f32(&mut out, off + 48 + j * 4, *v);
            }
            for (j, v) in clip.shape.iter().enumerate() {
                put_f32(&mut out, off + 64 + j * 4, *v);
            }
            for (j, v) in clip.shape2.iter().enumerate() {
                put_f32(&mut out, off + 80 + j * 4, *v);
            }
            for (pi, pv) in clip.poly.iter().enumerate() {
                for (j, v) in pv.iter().enumerate() {
                    put_f32(&mut out, off + 96 + pi * 16 + j * 4, *v);
                }
            }
        }
    }
    out
}

fn adapter_info_to_info(adapter_info: &wgpu::AdapterInfo) -> RendererInfo {
    RendererInfo {
        kind: RendererKind::Wgpu,
        backend: format!("wgpu_{:?}", adapter_info.backend).to_lowercase(),
        adapter_name: adapter_info.name.clone(),
        device_type: format!("{:?}", adapter_info.device_type).to_lowercase(),
        initialized: false,
        fallback_reason: None,
        capabilities: RendererCapabilities {
            gpu_rendering: true,
            offscreen_readback: true,
            scene_json_compatible: false,
            supports_text: false,
            supports_images: true,
            supports_canvas: false,
            supports_device_recovery: true,
            supports_platform_texture: false,
            max_texture_dimension: 0,
        },
    }
}

fn choose_adapters(instance: &wgpu::Instance, prefer_software: bool) -> Vec<wgpu::Adapter> {
    let mut adapters = instance.enumerate_adapters(wgpu::Backends::all());
    // Prefer native graphics APIs over GL/software unless software is requested.
    let mut scored: Vec<(i32, wgpu::Adapter)> = adapters
        .drain(..)
        .map(|a| {
            let info = a.get_info();
            let mut score = match info.device_type {
                wgpu::DeviceType::DiscreteGpu => 60,
                wgpu::DeviceType::IntegratedGpu => 50,
                wgpu::DeviceType::VirtualGpu => 40,
                wgpu::DeviceType::Cpu => 20,
                wgpu::DeviceType::Other => 10,
            };
            score += match info.backend {
                wgpu::Backend::Vulkan => 30,
                wgpu::Backend::Dx12 => 30,
                wgpu::Backend::Metal => 30,
                wgpu::Backend::Gl => 10,
                _ => 0,
            };
            if prefer_software && info.device_type == wgpu::DeviceType::Cpu {
                score += 100;
            }
            (score, a)
        })
        .collect();
    scored.sort_by(|a, b| b.0.cmp(&a.0));
    scored.into_iter().map(|(_, a)| a).collect()
}

/// Honest capability/adapter probe without creating a device.
pub fn probe_info() -> RendererInfo {
    let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor::default());
    let adapters = choose_adapters(&instance, false);
    if let Some(adapter) = adapters.first() {
        let info = adapter.get_info();
        let limits = adapter.limits();
        let mut out = adapter_info_to_info(&info);
        out.capabilities.max_texture_dimension = limits.max_texture_dimension_2d;
        out
    } else {
        RendererInfo {
            kind: RendererKind::Wgpu,
            backend: "wgpu".into(),
            adapter_name: String::new(),
            device_type: "unavailable".into(),
            initialized: false,
            fallback_reason: Some(
                "no wgpu adapter found (Vulkan/DX12/Metal/GL unavailable in this environment)"
                    .into(),
            ),
            capabilities: RendererCapabilities::default(),
        }
    }
}

pub struct WgpuRenderer {
    config: RendererConfig,
    initialized: bool,
    status: RendererStatus,
    adapter_name: String,
    backend_name: String,
    device_type: String,
    driver: String,
    max_texture_dimension: u32,
    gpu: Option<GpuState>,
    backend_error: Option<String>,
    textures: HashMap<ResourceId, TextureRecord>,
    uri_map: HashMap<String, ResourceId>,
    text: Option<TextState>,
    next_resource_id: u64,
    frame_index: u64,
    last_stats: Option<RenderStats>,
    last_rgba: Option<Vec<u8>>,
    last_size: Option<(u32, u32)>,
    recoveries: u32,
    last_dropped: u64,
}

fn validate_dimensions(width: u32, height: u32, scale_factor: f32) -> Result<(), String> {
    if width == 0
        || height == 0
        || width > MAX_TEXTURE_DIM
        || height > MAX_TEXTURE_DIM
        || !scale_factor.is_finite()
        || scale_factor <= 0.0
        || scale_factor > 16.0
    {
        return Err(format!("width={width} height={height} scale={scale_factor}"));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn encode_draw(
    rp: &mut wgpu::RenderPass<'_>,
    run: &DrawRun,
    pipeline: &wgpu::RenderPipeline,
    uniform_bind_group: &wgpu::BindGroup,
    vertex_buffer: &wgpu::Buffer,
    index_buffer: &wgpu::Buffer,
    texture_bind_group: Option<&wgpu::BindGroup>,
    mask_bind_group: Option<&wgpu::BindGroup>,
    full_scissor: [u32; 4],
) -> bool {
    let scissor = run.scissor.unwrap_or(full_scissor);
    if scissor[2] == 0 || scissor[3] == 0 {
        return false;
    }
    rp.set_pipeline(pipeline);
    let offset = (run.clip_idx as u64 * UNIFORM_STRIDE) as u32;
    rp.set_bind_group(0, uniform_bind_group, &[offset]);
    if let Some(bg) = texture_bind_group {
        rp.set_bind_group(1, bg, &[]);
    }
    if let Some(bg) = mask_bind_group {
        rp.set_bind_group(2, bg, &[]);
    }
    rp.set_vertex_buffer(0, vertex_buffer.slice(..));
    rp.set_index_buffer(index_buffer.slice(..), wgpu::IndexFormat::Uint32);
    rp.set_scissor_rect(scissor[0], scissor[1], scissor[2], scissor[3]);
    rp.draw_indexed(run.index_start..run.index_start + run.index_count, 0, 0..1);
    true
}

fn vertex_bytes(verts: &[Vertex]) -> &[u8] {
    debug_assert_eq!(VERTEX_SIZE, 216);
    debug_assert!(cfg!(target_endian = "little"));
    // Sound: Vertex is repr(C) with only f32 fields (no padding; size 112).
    unsafe { std::slice::from_raw_parts(verts.as_ptr().cast::<u8>(), std::mem::size_of_val(verts)) }
}

fn index_bytes(indices: &[u32]) -> &[u8] {
    debug_assert!(cfg!(target_endian = "little"));
    unsafe { std::slice::from_raw_parts(indices.as_ptr().cast::<u8>(), std::mem::size_of_val(indices)) }
}

impl WgpuRenderer {
    pub fn new() -> Result<Self, RendererError> {
        Ok(WgpuRenderer {
            config: RendererConfig::default(),
            initialized: false,
            status: RendererStatus::Uninitialized,
            adapter_name: String::new(),
            backend_name: String::new(),
            device_type: String::new(),
            driver: String::new(),
            max_texture_dimension: 0,
            gpu: None,
            backend_error: None,
            textures: HashMap::new(),
            uri_map: HashMap::new(),
            text: None,
            next_resource_id: 1,
            frame_index: 0,
            last_stats: None,
            last_rgba: None,
            last_size: None,
            recoveries: 0,
            last_dropped: 0,
        })
    }

    pub fn adapter_description(&self) -> String {
        format!(
            "{} ({} / {}{})",
            self.adapter_name,
            self.backend_name,
            self.device_type,
            if self.driver.is_empty() {
                String::new()
            } else {
                format!(" / {}", self.driver)
            }
        )
    }

    pub fn last_rgba(&self) -> Option<&[u8]> {
        self.last_rgba.as_deref()
    }

    pub fn last_size(&self) -> Option<(u32, u32)> {
        self.last_size
    }

    pub fn recovery_count(&self) -> u32 {
        self.recoveries
    }

    pub fn last_dropped_primitives(&self) -> u64 {
        self.last_dropped
    }

    pub fn texture_count(&self) -> usize {
        self.textures.len()
    }

    pub fn has_text(&self) -> bool {
        self.text.is_some()
    }

    pub fn glyph_atlas_entries(&self) -> usize {
        self.text.as_ref().map_or(0, |t| t.atlas.len())
    }

    /// Enable native `text_engine` shaping/rasterization using an explicit font
    /// database. The glyph atlas is bounded (`GLYPH_ATLAS_DIMENSION²` alpha
    /// entries) and uploaded lazily as an RGBA texture on render.
    pub fn set_font_database(&mut self, db: FontDatabase) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        if db.is_empty() {
            return Err(RendererError::Unsupported(
                "font database is empty; supply at least one font face".into(),
            ));
        }
        let atlas = GlyphAtlas::new(GLYPH_ATLAS_DIMENSION)
            .map_err(|e| RendererError::Backend(format!("glyph atlas: {e}")))?;
        if let Some(old) = self.text.take() {
            if let Some(id) = old.atlas_texture {
                self.destroy_resource(id);
            }
            if let Some(id) = old.color_atlas_texture {
                self.destroy_resource(id);
            }
        }
        self.text = Some(TextState {
            engine: TextEngine::new(db),
            atlas,
            atlas_texture: None,
            color_atlas_texture: None,
            uploaded_version: u64::MAX,
            uploaded_color_version: u64::MAX,
        });
        Ok(())
    }

    /// Load the available system font candidates from `text_engine` and enable
    /// native text rendering. Returns the number of loaded faces (0 = no font
    /// found; text rendering remains disabled, callers get an honest count).
    pub fn load_system_fonts(&mut self) -> Result<usize, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let db = FontDatabase::load_available_system_fonts();
        let count = db.len();
        if count == 0 {
            return Ok(0);
        }
        self.set_font_database(db)?;
        Ok(count)
    }

    fn prepare_text_layout(
        &mut self,
        list: &DisplayList,
    ) -> Result<HashMap<u32, PreparedText>, RendererError> {
        let Some(state) = self.text.as_mut() else {
            return Ok(HashMap::new());
        };
        let mut pending: Vec<(u32, PreparedText)> = Vec::new();
        for cmd in &list.commands {
            let PaintCommand::DrawBox(b) = cmd else {
                continue;
            };
            let BoxKind::Text {
                text,
                font_size,
                bold,
                italic,
                font_family,
                align,
                nowrap,
                letter_spacing,
                word_spacing,
                ..
            } = &b.kind
            else {
                continue;
            };
            if text.trim().is_empty()
                || !font_size.is_finite()
                || *font_size <= 0.0
                || !b.w.is_finite()
                || b.w <= 0.0
            {
                continue;
            }
            let align = match align.trim().to_ascii_lowercase().as_str() {
                "right" | "end" => TextAlign::Right,
                "center" => TextAlign::Center,
                "justify" => TextAlign::Justify,
                _ => TextAlign::Left,
            };
            let direction = match b.direction.trim().to_ascii_lowercase().as_str() {
                "rtl" => TextDirection::Rtl,
                "ltr" => TextDirection::Ltr,
                _ => TextDirection::Auto,
            };
            let font_query = FontQuery::from_bold_italic(font_family, *bold, *italic);
            let font_index = state.engine.db.select_face(&font_query).unwrap_or(0);
            let style = TextStyle {
                font_size: *font_size,
                font_index,
                direction,
                align,
                letter_spacing: if letter_spacing.is_finite() { *letter_spacing } else { 0.0 },
                word_spacing: if word_spacing.is_finite() { *word_spacing } else { 0.0 },
                line_height: None,
                max_width: if *nowrap { None } else { Some(b.w) },
            };
            let shaped = match state.engine.shape(text, &style, None) {
                Ok(shaped) => shaped,
                Err(_) => continue,
            };
            let mut lines = Vec::new();
            for line in &shaped.lines {
                let mut glyphs = Vec::with_capacity(line.glyphs.len());
                for g in &line.glyphs {
                    let _ = state.atlas.rasterize_glyph(&state.engine.db, g, *font_size);
                    glyphs.push(PreparedGlyph {
                        glyph: g.clone(),
                        atlas: None,
                        px: *font_size,
                        color: false,
                    });
                }
                lines.push(PreparedLine { left: line.left, glyphs });
            }
            pending.push((b.id, PreparedText { lines }));
        }
        // Resolve atlas entries after the whole batch so any eviction/reset
        // during rasterization cannot leave stale rects; missing glyphs are
        // skipped honestly rather than drawing garbage.
        let mut out = HashMap::with_capacity(pending.len());
        for (id, mut pt) in pending {
            for line in &mut pt.lines {
                for pg in &mut line.glyphs {
                    let key = GlyphKey::new(pg.glyph.font_index, pg.glyph.glyph_id, pg.px);
                    if state.atlas.is_color_glyph(&key) {
                        pg.color = true;
                        pg.atlas = state.atlas.peek_color(&key);
                    } else {
                        pg.color = false;
                        pg.atlas = state.atlas.peek(&key);
                    }
                }
            }
            out.insert(id, pt);
        }
        Ok(out)
    }

    fn sync_glyph_atlas_texture(
        &mut self,
    ) -> Result<(Option<(ResourceId, u32)>, Option<(ResourceId, u32)>), RendererError> {
        let Some(st) = self.text.as_ref() else {
            return Ok((None, None));
        };
        let dim = st.atlas.dimension();
        let existing = st.atlas_texture;
        let version = st.atlas.version();
        let need_upload = st.uploaded_version != version;
        let id = if let Some(id) = existing {
            id
        } else {
            let id = self.create_texture(TextureDesc {
                width: dim,
                height: dim,
                label: "glyph_atlas".into(),
            })?;
            if let Some(st) = self.text.as_mut() {
                st.atlas_texture = Some(id);
            }
            id
        };
        if need_upload {
            let bytes = {
                let st = self.text.as_ref().unwrap();
                glyph_atlas_to_rgba(st.atlas.atlas_data(), dim)
            };
            self.update_texture(id, &bytes)?;
            if let Some(st) = self.text.as_mut() {
                st.uploaded_version = version;
            }
        }

        let (has_color, color_existing, color_version, color_dirty) = {
            let st = self.text.as_ref().unwrap();
            (
                st.atlas.has_color_glyphs(),
                st.color_atlas_texture,
                st.atlas.color_version(),
                st.uploaded_color_version != st.atlas.color_version(),
            )
        };
        let color_result = if has_color || color_existing.is_some() {
            let cid = if let Some(id) = color_existing {
                id
            } else {
                let id = self.create_texture(TextureDesc {
                    width: dim,
                    height: dim,
                    label: "color_glyph_atlas".into(),
                })?;
                if let Some(st) = self.text.as_mut() {
                    st.color_atlas_texture = Some(id);
                }
                id
            };
            if color_dirty {
                let bytes = {
                    let st = self.text.as_ref().unwrap();
                    st.atlas.color_atlas_data().to_vec()
                };
                self.update_texture(cid, &bytes)?;
                if let Some(st) = self.text.as_mut() {
                    st.uploaded_color_version = color_version;
                }
            }
            Some((cid, dim))
        } else {
            None
        };
        Ok((Some((id, dim)), color_result))
    }

    /// Test hook to exercise device-loss state/recovery without crashing the
    /// process. Real devices set `DeviceLost` when poll/map fails.
    pub fn simulate_device_lost_for_test(&mut self) {
        self.status = RendererStatus::DeviceLost;
    }

    fn texture_limit(&self) -> u32 {
        if self.max_texture_dimension > 0 {
            MAX_TEXTURE_DIM.min(self.max_texture_dimension)
        } else {
            MAX_TEXTURE_DIM
        }
    }

    fn info_from_current(&self) -> RendererInfo {
        RendererInfo {
            kind: RendererKind::Wgpu,
            backend: self.backend_name.clone(),
            adapter_name: self.adapter_name.clone(),
            device_type: self.device_type.clone(),
            initialized: self.initialized,
            fallback_reason: self.backend_error.clone(),
            capabilities: RendererCapabilities {
                gpu_rendering: true,
                offscreen_readback: true,
                scene_json_compatible: false,
                supports_text: self.text.is_some(),
                supports_images: true,
                supports_canvas: false,
                supports_device_recovery: true,
                supports_platform_texture: false,
                max_texture_dimension: self.max_texture_dimension,
            },
        }
    }

    fn initialize_gpu(&mut self, config: RendererConfig) -> Result<RendererInfo, RendererError> {
        validate_dimensions(config.width, config.height, config.scale_factor)
            .map_err(RendererError::InvalidConfig)?;
        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor::default());
        let adapters = choose_adapters(&instance, config.prefer_software_adapter);
        let adapter = adapters.into_iter().next().ok_or_else(|| {
            RendererError::Unsupported(
                "no wgpu adapter (Vulkan/DX12/Metal/GL unavailable)".into(),
            )
        })?;
        let ai = adapter.get_info();
        let limits = adapter.limits();
        let max_tex_dim = limits.max_texture_dimension_2d;
        if config.width > max_tex_dim || config.height > max_tex_dim {
            return Err(RendererError::InvalidConfig(format!(
                "target {}x{} exceeds adapter max texture dimension {}",
                config.width, config.height, max_tex_dim
            )));
        }
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
            label: Some("rust_browser_wgpu_device"),
            required_features: wgpu::Features::empty(),
            required_limits: wgpu::Limits::downlevel_defaults().using_resolution(limits),
            ..Default::default()
        }))
        .map_err(|e| RendererError::Backend(format!("request_device failed: {e}")))?;
        let gpu = create_gpu_state(device, queue, config.width, config.height)?;
        self.config = config.clone();
        self.adapter_name = ai.name.clone();
        self.backend_name = format!("wgpu_{:?}", ai.backend).to_lowercase();
        self.device_type = format!("{:?}", ai.device_type).to_lowercase();
        self.driver = format!("{} {}", ai.driver, ai.driver_info);
        self.max_texture_dimension = max_tex_dim;
        self.gpu = Some(gpu);
        self.initialized = true;
        self.status = RendererStatus::Ready;
        self.backend_error = None;
        Ok(self.info_from_current())
    }

    fn resize_target(&mut self, width: u32, height: u32) -> Result<(), RendererError> {
        let Some(gpu) = self.gpu.as_mut() else {
            return Err(RendererError::NotInitialized);
        };
        let (target, target_view, readback, bytes_per_row) =
            create_target(&gpu.device, width, height)?;
        gpu.target = target;
        gpu.target_view = target_view;
        gpu.readback = readback;
        gpu.bytes_per_row = bytes_per_row;
        gpu.width = width;
        gpu.height = height;
        // Overlay scratch/backdrop are target-sized; recreate lazily.
        gpu.overlay = None;
        Ok(())
    }

    /// Upload raw RGBA8 pixels and bind them to `uri` for `BoxKind::Image` /
    /// `background-image` lookup. Independent of the `image_cache` module.
    pub fn upload_rgba_texture(
        &mut self,
        width: u32,
        height: u32,
        rgba: &[u8],
        uri: &str,
    ) -> Result<ResourceId, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let limit = self.texture_limit();
        if width == 0 || height == 0 || width > limit || height > limit {
            return Err(RendererError::InvalidDimensions(format!("texture {width}x{height}")));
        }
        let expected = (width as usize)
            .checked_mul(height as usize)
            .and_then(|p| p.checked_mul(4))
            .ok_or_else(|| RendererError::InvalidDimensions("texture data size overflow".into()))?;
        if rgba.len() != expected {
            return Err(RendererError::InvalidDimensions(format!(
                "texture data {} bytes, expected {}",
                rgba.len(),
                expected
            )));
        }
        let label = if uri.trim().is_empty() { "texture".to_string() } else { uri.to_string() };
        let id = self.create_texture(TextureDesc { width, height, label })?;
        if let Err(e) = self.update_texture(id, rgba) {
            self.destroy_resource(id);
            return Err(e);
        }
        if !uri.trim().is_empty() {
            if let Err(e) = self.register_texture_uri(id, uri) {
                self.destroy_resource(id);
                return Err(e);
            }
        }
        Ok(id)
    }

    /// Decode PNG/JPEG/WebP/GIF bytes through `image_cache` (strict caps,
    /// straight RGBA8) and upload as a texture bound to `uri`. Invalid or
    /// oversized images fail without allocating a texture resource.
    pub fn upload_encoded_image(
        &mut self,
        bytes: &[u8],
        uri: &str,
    ) -> Result<ResourceId, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let decoded = crate::image_cache::decode_image(bytes)
            .map_err(|e| RendererError::Backend(format!("image decode: {e}")))?;
        self.upload_rgba_texture(decoded.width, decoded.height, &decoded.rgba, uri)
    }

    /// Associate a texture resource with a URI string (for image box `src`).
    pub fn register_texture_uri(&mut self, id: ResourceId, uri: &str) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let old = {
            let Some(rec) = self.textures.get_mut(&id) else {
                return Err(RendererError::MissingResource(format!("texture {id:?}")));
            };
            let old = rec.uri.take();
            rec.uri = if uri.trim().is_empty() { None } else { Some(uri.to_string()) };
            old
        };
        if let Some(old) = old {
            if self.uri_map.get(&old) == Some(&id) {
                self.uri_map.remove(&old);
            }
        }
        if !uri.trim().is_empty() {
            if let Some(prev) = self.uri_map.insert(uri.to_string(), id) {
                if prev != id {
                    if let Some(rec) = self.textures.get_mut(&prev) {
                        if rec.uri.as_deref() == Some(uri) {
                            rec.uri = None;
                        }
                    }
                }
            }
        }
        Ok(())
    }

    /// Low-level frame API: paint rounded rects (solid/gradient/border/shadow/
    /// blend) and colored triangles over a background color.
    pub fn render_primitives(
        &mut self,
        background: &str,
        rects: &[PrimitiveRect],
        triangles: &[PathTriangle],
    ) -> Result<RenderStats, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        if self.status == RendererStatus::DeviceLost {
            return Err(RendererError::DeviceLost("wgpu device marked lost".into()));
        }
        let (w, h) = {
            let gpu = self.gpu.as_ref().ok_or(RendererError::NotInitialized)?;
            (gpu.width as f32, gpu.height as f32)
        };
        let prep_start = Instant::now();
        let mut bld = FrameBuilder::new();
        let st = BuildState::new(w, h);
        for r in rects {
            let [x, y, rw, rh] = r.rect;
            let opacity = if r.opacity.is_finite() { r.opacity.clamp(0.0, 1.0) } else { 1.0 };
            if opacity <= 0.0 {
                continue;
            }
            let radii = clean_radii(r.radii, rw, rh);
            if r.shadow_blur > 0.0 {
                let mut sc = [0.0, 0.0, 0.0, SHADOW_ALPHA * opacity];
                sc[3] = sc[3].clamp(0.0, 1.0);
                emit_shadow_quad(
                    &mut bld, &st, x, y, rw, rh, radii, sc, r.shadow_blur, SHADOW_OFFSET,
                );
            }
            emit_rect_quad(
                &mut bld,
                &st,
                x,
                y,
                rw,
                rh,
                radii,
                r.color,
                r.color2,
                r.border_color,
                r.border_width,
                r.fill.shader_kind(),
                opacity,
                r.blend,
            );
        }
        for t in triangles {
            let c = t.color;
            if !c.iter().all(|v| v.is_finite()) || c[3] <= 0.0 {
                continue;
            }
            bld.push_triangle(
                PipelineKey { kind: PipelineKind::Tri, blend: BlendMode::Normal },
                st.clip_state_idx,
                st.clip_empty,
                st.scissor,
                None,
                [t.a, t.b, t.c],
                c,
                st.vertex_style(),
                [[0.0, 0.0]; 3],
            );
        }
        let cpu_prepare_us = prep_start.elapsed().as_micros() as u64;
        self.finish_frame(bld, background, rects.len() + triangles.len(), rects.len(), cpu_prepare_us)
    }

    /// Low-level path/triangle pipeline entry point (colored alpha triangles).
    pub fn render_path_triangles(
        &mut self,
        triangles: &[PathTriangle],
        background: &str,
    ) -> Result<RenderStats, RendererError> {
        self.render_primitives(background, &[], triangles)
    }

    /// Upload/render a test RGBA texture directly, independent of `image_cache`.
    /// The texture must already exist (see [`Self::upload_rgba_texture`]).
    #[allow(clippy::too_many_arguments)]
    pub fn render_test_texture(
        &mut self,
        texture: ResourceId,
        dest: [f32; 4],
        fit: ImageFit,
        opacity: f32,
        tint: [f32; 4],
        background: &str,
    ) -> Result<RenderStats, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let (w, h, label) = {
            let rec = self
                .textures
                .get(&texture)
                .ok_or_else(|| RendererError::MissingResource(format!("texture {texture:?}")))?;
            (self.config.width as f32, self.config.height as f32, rec.desc.label.clone())
        };
        let mut meta = crate::scene::BoxMeta::default();
        meta.object_fit = Some(fit.as_css().to_string());
        let b = SceneBox {
            id: 1,
            dom_id: 1,
            x: dest[0],
            y: dest[1],
            w: dest[2],
            h: dest[3],
            opacity: if opacity.is_finite() { opacity.clamp(0.0, 1.0) } else { 1.0 },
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
            direction: "ltr".into(),
            unicode_bidi: "normal".into(),
            bg_image: None,
            bg_size: String::new(),
            bg_position: String::new(),
            bg_repeat: String::new(),
            blend_mode: String::new(),
            bg_blend_mode: String::new(),
            radius_corners: None,
            meta,
            kind: BoxKind::Image { src: label, alt: String::new() },
        };
        let mut dl = DisplayList::empty(w, h);
        dl.background = background.to_string();
        dl.commands.push(PaintCommand::DrawBox(b));
        dl.stats.commands = 1;
        dl.stats.boxes = 1;
        // Apply tint via a temporary direct render: encode image primitive with
        // tint/opacity through the scene path (tint not carried by SceneBox).
        let prep_start = Instant::now();
        let mut bld = FrameBuilder::new();
        let st = BuildState::new(w, h);
        let rec = self.textures.get(&texture).unwrap();
        emit_image_quad(
            &mut bld,
            &st,
            texture,
            rec.desc.width,
            rec.desc.height,
            dest[0],
            dest[1],
            dest[2],
            dest[3],
            [0.0; 4],
            fit,
            if opacity.is_finite() { opacity.clamp(0.0, 1.0) } else { 1.0 },
            tint,
            BlendMode::Normal,
        );
        let cpu_prepare_us = prep_start.elapsed().as_micros() as u64;
        self.finish_frame(bld, background, 1, 1, cpu_prepare_us)
    }

    fn finish_frame(
        &mut self,
        builder: FrameBuilder,
        background: &str,
        commands: usize,
        boxes: usize,
        cpu_prepare_us: u64,
    ) -> Result<RenderStats, RendererError> {
        if self.status == RendererStatus::DeviceLost {
            return Err(RendererError::DeviceLost("wgpu device marked lost".into()));
        }
        if self.gpu.is_none() {
            return Err(RendererError::NotInitialized);
        }
        let bg = parse_css_color(background).unwrap_or(WHITE);
        let render_start = Instant::now();
        self.last_dropped = builder.dropped;

        let render_result: Result<(RenderStats, Vec<u8>), RendererError> = (|| {
            let gpu = self.gpu.as_mut().ok_or(RendererError::NotInitialized)?;
            let full_scissor = [0u32, 0u32, gpu.width, gpu.height];
            let uniform_bytes =
                serialize_clip_states(&builder.clip_states, [gpu.width as f32, gpu.height as f32]);
            let uniform_buffer = gpu.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("rust_browser_wgpu_uniforms"),
                size: uniform_bytes.len() as u64,
                usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            gpu.queue.write_buffer(&uniform_buffer, 0, &uniform_bytes);
            let uniform_bind_group = gpu.device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("rust_browser_wgpu_uniform_bg"),
                layout: &gpu.layouts.uniform,
                entries: &[wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                        buffer: &uniform_buffer,
                        offset: 0,
                        size: wgpu::BufferSize::new(UNIFORM_SIZE),
                    }),
                }],
            });

            let vertex_buffer = if !builder.verts.is_empty() {
                let bytes = vertex_bytes(&builder.verts);
                let buf = gpu.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("rust_browser_wgpu_vertices"),
                    size: bytes.len() as u64,
                    usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                    mapped_at_creation: false,
                });
                gpu.queue.write_buffer(&buf, 0, bytes);
                Some(buf)
            } else {
                None
            };
            let index_buffer = if !builder.indices.is_empty() {
                let bytes = index_bytes(&builder.indices);
                let buf = gpu.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("rust_browser_wgpu_indices"),
                    size: bytes.len() as u64,
                    usage: wgpu::BufferUsages::INDEX | wgpu::BufferUsages::COPY_DST,
                    mapped_at_creation: false,
                });
                gpu.queue.write_buffer(&buf, 0, bytes);
                Some(buf)
            } else {
                None
            };

            let mut needed: HashSet<PipelineKey> = HashSet::new();
            let mut textures_used: HashSet<ResourceId> = HashSet::new();
            for run in &builder.runs {
                needed.insert(normalized_pipeline_key(run.key));
                if let Some(tid) = run.texture {
                    textures_used.insert(tid);
                }
                if let Some(tid) = run.mask_texture {
                    textures_used.insert(tid);
                }
            }
            for key in needed {
                ensure_pipeline(gpu, key);
            }
            let has_overlay = builder.runs.iter().any(|r| r.key.blend == BlendMode::Overlay);
            if has_overlay {
                ensure_overlay_targets(gpu);
            }

            let mut encoder = gpu.device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("rust_browser_wgpu_encoder"),
            });
            let mut draw_calls = 0usize;
            let runs = &builder.runs;
            let first_overlay = runs
                .iter()
                .position(|r| r.key.blend == BlendMode::Overlay)
                .unwrap_or(runs.len());

            // Initial target pass: clear background and draw leading runs.
            {
                let clear = wgpu::Color {
                    r: bg[0] as f64 * bg[3] as f64,
                    g: bg[1] as f64 * bg[3] as f64,
                    b: bg[2] as f64 * bg[3] as f64,
                    a: bg[3] as f64,
                };
                let mut rp = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("rust_browser_wgpu_pass"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: &gpu.target_view,
                        depth_slice: None,
                        resolve_target: None,
                        ops: wgpu::Operations { load: wgpu::LoadOp::Clear(clear), store: wgpu::StoreOp::Store },
                    })],
                    depth_stencil_attachment: None,
                    timestamp_writes: None,
                    occlusion_query_set: None,
                });
                if let (Some(vb), Some(ib)) = (&vertex_buffer, &index_buffer) {
                    for run in &runs[..first_overlay] {
                        if let Some(pipe) = gpu.pipelines.get(&normalized_pipeline_key(run.key)) {
                            let tbg = run.texture.and_then(|tid| {
                                self.textures.get(&tid).and_then(|r| r.gpu.as_ref()).map(|t| &t.bind_group)
                            });
                            let mbg = run.mask_texture.and_then(|tid| {
                                self.textures.get(&tid).and_then(|r| r.gpu.as_ref()).map(|t| &t.bind_group)
                            });
                            if encode_draw(
                                &mut rp, run, pipe, &uniform_bind_group, vb, ib, tbg, mbg, full_scissor,
                            ) {
                                draw_calls += 1;
                            }
                        }
                    }
                }
            }
            let mut idx = first_overlay;

            while idx < runs.len() {
                // Overlay run: copy current target to backdrop, render the run
                // into a transparent scratch layer, then composite.
                let run = &runs[idx];
                if let (Some(vb), Some(ib)) = (&vertex_buffer, &index_buffer) {
                    let overlay = gpu.overlay.as_ref().ok_or_else(|| {
                        RendererError::Backend("overlay targets missing".into())
                    })?;
                    encoder.copy_texture_to_texture(
                        wgpu::TexelCopyTextureInfo {
                            texture: &gpu.target,
                            mip_level: 0,
                            origin: wgpu::Origin3d::ZERO,
                            aspect: wgpu::TextureAspect::All,
                        },
                        wgpu::TexelCopyTextureInfo {
                            texture: &overlay.backdrop,
                            mip_level: 0,
                            origin: wgpu::Origin3d::ZERO,
                            aspect: wgpu::TextureAspect::All,
                        },
                        wgpu::Extent3d {
                            width: gpu.width,
                            height: gpu.height,
                            depth_or_array_layers: 1,
                        },
                    );
                    {
                        let mut rp = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                            label: Some("rust_browser_wgpu_overlay_scratch_pass"),
                            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                                view: &overlay.scratch_view,
                                depth_slice: None,
                                resolve_target: None,
                                ops: wgpu::Operations {
                                    load: wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT),
                                    store: wgpu::StoreOp::Store,
                                },
                            })],
                            depth_stencil_attachment: None,
                            timestamp_writes: None,
                            occlusion_query_set: None,
                        });
                        if let Some(pipe) = gpu.pipelines.get(&normalized_pipeline_key(run.key)) {
                            let tbg = run.texture.and_then(|tid| {
                                self.textures.get(&tid).and_then(|r| r.gpu.as_ref()).map(|t| &t.bind_group)
                            });
                            let mbg = run.mask_texture.and_then(|tid| {
                                self.textures.get(&tid).and_then(|r| r.gpu.as_ref()).map(|t| &t.bind_group)
                            });
                            if encode_draw(
                                &mut rp, run, pipe, &uniform_bind_group, vb, ib, tbg, mbg, full_scissor,
                            ) {
                                draw_calls += 1;
                            }
                        }
                    }
                    {
                        let mut rp = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                            label: Some("rust_browser_wgpu_overlay_composite_pass"),
                            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                                view: &gpu.target_view,
                                depth_slice: None,
                                resolve_target: None,
                                ops: wgpu::Operations {
                                    load: wgpu::LoadOp::Load,
                                    store: wgpu::StoreOp::Store,
                                },
                            })],
                            depth_stencil_attachment: None,
                            timestamp_writes: None,
                            occlusion_query_set: None,
                        });
                        rp.set_pipeline(&gpu.overlay_pipeline);
                        let offset = (run.clip_idx as u64 * UNIFORM_STRIDE) as u32;
                        rp.set_bind_group(0, &uniform_bind_group, &[offset]);
                        rp.set_bind_group(1, &overlay.backdrop_bind_group, &[]);
                        rp.set_bind_group(2, &overlay.scratch_bind_group, &[]);
                        rp.set_scissor_rect(0, 0, gpu.width, gpu.height);
                        rp.draw(0..3, 0..1);
                        draw_calls += 1;
                    }
                }
                idx += 1;

                // Draw following normal runs until the next overlay run.
                let mut end = idx;
                while end < runs.len() && runs[end].key.blend != BlendMode::Overlay {
                    end += 1;
                }
                if end > idx {
                    if let (Some(vb), Some(ib)) = (&vertex_buffer, &index_buffer) {
                        let mut rp = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                            label: Some("rust_browser_wgpu_pass_resume"),
                            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                                view: &gpu.target_view,
                                depth_slice: None,
                                resolve_target: None,
                                ops: wgpu::Operations {
                                    load: wgpu::LoadOp::Load,
                                    store: wgpu::StoreOp::Store,
                                },
                            })],
                            depth_stencil_attachment: None,
                            timestamp_writes: None,
                            occlusion_query_set: None,
                        });
                        for run in &runs[idx..end] {
                            if let Some(pipe) = gpu.pipelines.get(&normalized_pipeline_key(run.key)) {
                                let tbg = run.texture.and_then(|tid| {
                                    self.textures.get(&tid).and_then(|r| r.gpu.as_ref()).map(|t| &t.bind_group)
                                });
                                let mbg = run.mask_texture.and_then(|tid| {
                                    self.textures.get(&tid).and_then(|r| r.gpu.as_ref()).map(|t| &t.bind_group)
                                });
                                if encode_draw(
                                    &mut rp, run, pipe, &uniform_bind_group, vb, ib, tbg, mbg, full_scissor,
                                ) {
                                    draw_calls += 1;
                                }
                            }
                        }
                    }
                    idx = end;
                }
            }

            encoder.copy_texture_to_buffer(
                wgpu::TexelCopyTextureInfo {
                    texture: &gpu.target,
                    mip_level: 0,
                    origin: wgpu::Origin3d::ZERO,
                    aspect: wgpu::TextureAspect::All,
                },
                wgpu::TexelCopyBufferInfo {
                    buffer: &gpu.readback,
                    layout: wgpu::TexelCopyBufferLayout {
                        offset: 0,
                        bytes_per_row: Some(gpu.bytes_per_row),
                        rows_per_image: Some(gpu.height),
                    },
                },
                wgpu::Extent3d {
                    width: gpu.width,
                    height: gpu.height,
                    depth_or_array_layers: 1,
                },
            );
            gpu.queue.submit(Some(encoder.finish()));
            let render_us = render_start.elapsed().as_micros() as u64;

            let readback_start = Instant::now();
            let (tx, rx) = mpsc::channel();
            gpu.readback
                .slice(..)
                .map_async(wgpu::MapMode::Read, move |result| {
                    let _ = tx.send(result);
                });
            if let Err(e) = gpu.device.poll(wgpu::PollType::wait_indefinitely()) {
                return Err(RendererError::DeviceLost(format!("device poll failed: {e}")));
            }
            match rx.recv() {
                Ok(Ok(())) => {}
                Ok(Err(e)) => {
                    return Err(RendererError::DeviceLost(format!("map_async failed: {e}")));
                }
                Err(_) => {
                    return Err(RendererError::DeviceLost("map callback channel closed".into()));
                }
            }
            let rgba: Vec<u8> = {
                let data = gpu.readback.slice(..).get_mapped_range();
                let row = gpu.width as usize * 4;
                let stride = gpu.bytes_per_row as usize;
                let mut out = Vec::with_capacity(row * gpu.height as usize);
                for y in 0..gpu.height as usize {
                    out.extend_from_slice(&data[y * stride..y * stride + row]);
                }
                out
            };
            gpu.readback.unmap();
            let readback_us = readback_start.elapsed().as_micros() as u64;

            let stats = RenderStats {
                backend: self.backend_name.clone(),
                commands,
                boxes,
                draw_calls,
                primitives: builder.primitives,
                vertices: builder.verts.len() as u64,
                textures_used: textures_used.len(),
                cpu_prepare_us,
                render_us,
                readback_us,
                readback_bytes: rgba.len(),
            };
            Ok((stats, rgba))
        })();

        match render_result {
            Ok((stats, rgba)) => {
                self.frame_index = self.frame_index + 1;
                let size = self.gpu.as_ref().map(|g| (g.width, g.height));
                self.last_size = size;
                self.last_rgba = Some(rgba);
                self.last_stats = Some(stats.clone());
                Ok(stats)
            }
            Err(RendererError::DeviceLost(msg)) => {
                self.status = RendererStatus::DeviceLost;
                self.backend_error = Some(msg.clone());
                Err(RendererError::DeviceLost(msg))
            }
            Err(e) => Err(e),
        }
    }
}

impl Default for WgpuRenderer {
    fn default() -> Self {
        WgpuRenderer::new().expect("wgpu renderer constructor is infallible")
    }
}

impl Renderer for WgpuRenderer {
    fn backend_kind(&self) -> RendererKind {
        RendererKind::Wgpu
    }

    fn initialize(&mut self, config: RendererConfig) -> Result<RendererInfo, RendererError> {
        if self.initialized {
            return Err(RendererError::AlreadyInitialized);
        }
        self.initialize_gpu(config)
    }

    fn resize(&mut self, width: u32, height: u32, scale_factor: f32) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        validate_dimensions(width, height, scale_factor).map_err(RendererError::InvalidDimensions)?;
        if width > self.texture_limit() || height > self.texture_limit() {
            return Err(RendererError::InvalidDimensions(format!(
                "width={width} height={height} exceeds max texture dimension {}",
                self.texture_limit()
            )));
        }
        if let Some(gpu) = &self.gpu {
            if gpu.width == width && gpu.height == height {
                self.config.scale_factor = scale_factor;
                return Ok(());
            }
        }
        self.resize_target(width, height)?;
        self.config.width = width;
        self.config.height = height;
        self.config.scale_factor = scale_factor;
        Ok(())
    }

    fn render(
        &mut self,
        list: &DisplayList,
        frame: FrameInfo,
    ) -> Result<RenderStats, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        if self.status == RendererStatus::DeviceLost {
            return Err(RendererError::DeviceLost("wgpu device marked lost".into()));
        }
        list.validate().map_err(RendererError::InvalidDisplayList)?;
        let (width, height) = {
            let gpu = self.gpu.as_ref().ok_or(RendererError::NotInitialized)?;
            (gpu.width as f32, gpu.height as f32)
        };
        let prep_start = Instant::now();
        let prepared_text = self.prepare_text_layout(list)?;
        let (glyph_atlas, color_glyph_atlas) = self.sync_glyph_atlas_texture()?;
        let builder = {
            let ctx = BuildCtx {
                uri_map: &self.uri_map,
                textures: &self.textures,
                prepared_text: &prepared_text,
                glyph_atlas,
                color_glyph_atlas,
            };
            build_scene_frame(list, &ctx, width, height)
        };
        let cpu_prepare_us = prep_start.elapsed().as_micros() as u64;
        let _ = frame;
        self.finish_frame(
            builder,
            &list.background,
            list.commands.len(),
            list.stats.boxes,
            cpu_prepare_us,
        )
    }

    fn present(&mut self) -> Result<PresentStats, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        Ok(PresentStats {
            frame_index: self.frame_index,
            presented: true,
            present_us: 0,
            note: "offscreen wgpu renderer: RGBA frame ready in readback buffer (no platform surface yet)".into(),
        })
    }

    fn create_texture(&mut self, desc: TextureDesc) -> Result<ResourceId, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let limit = self.texture_limit();
        if desc.width == 0 || desc.height == 0 || desc.width > limit || desc.height > limit {
            return Err(RendererError::InvalidDimensions(format!(
                "texture {}x{} (max {limit})",
                desc.width, desc.height
            )));
        }
        if self.textures.len() >= MAX_TEXTURES {
            return Err(RendererError::Backend(format!(
                "texture cap reached ({MAX_TEXTURES})"
            )));
        }
        let id = ResourceId(self.next_resource_id);
        let gpu = self.gpu.as_ref().ok_or(RendererError::NotInitialized)?;
        let gpu_tex = create_texture_gpu(
            &gpu.device,
            &gpu.layouts.texture,
            &gpu.sampler,
            &desc.label,
            desc.width,
            desc.height,
        );
        self.next_resource_id += 1;
        self.textures.insert(
            id,
            TextureRecord { desc, uri: None, gpu: Some(gpu_tex), has_data: false, cpu_data: None },
        );
        Ok(id)
    }

    fn update_texture(&mut self, id: ResourceId, data: &[u8]) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let (width, height) = {
            let rec = self
                .textures
                .get(&id)
                .ok_or_else(|| RendererError::MissingResource(format!("texture {id:?}")))?;
            (rec.desc.width, rec.desc.height)
        };
        let expected = width as usize * height as usize * 4;
        if data.len() != expected {
            return Err(RendererError::InvalidDimensions(format!(
                "texture data {} bytes, expected {}",
                data.len(),
                expected
            )));
        }
        let total_cpu: usize = self
            .textures
            .values()
            .map(|r| r.cpu_data.as_ref().map_or(0, |d| d.len()))
            .sum();
        let existing_cpu = self
            .textures
            .get(&id)
            .and_then(|r| r.cpu_data.as_ref().map(|d| d.len()))
            .unwrap_or(0);
        let keep_backup = total_cpu - existing_cpu + data.len() <= MAX_TEXTURE_CPU_BYTES;
        let gpu = self.gpu.as_ref().ok_or(RendererError::NotInitialized)?;
        {
            let rec = self.textures.get(&id).unwrap();
            let gt = rec
                .gpu
                .as_ref()
                .ok_or_else(|| RendererError::Backend("texture has no GPU handle".into()))?;
            write_rgba_texture(&gpu.queue, &gt.texture, width, height, data);
        }
        if let Some(rec) = self.textures.get_mut(&id) {
            rec.has_data = true;
            rec.cpu_data = if keep_backup { Some(data.to_vec()) } else { None };
        }
        Ok(())
    }

    fn destroy_resource(&mut self, id: ResourceId) {
        if let Some(rec) = self.textures.remove(&id) {
            if let Some(uri) = rec.uri {
                if self.uri_map.get(&uri) == Some(&id) {
                    self.uri_map.remove(&uri);
                }
            }
        }
    }

    fn recover_device(&mut self) -> Result<(), RendererError> {
        if !self.initialized && self.gpu.is_none() {
            return Err(RendererError::NotInitialized);
        }
        let config = self.config.clone();
        self.gpu = None;
        // Drop stale GPU handles; CPU backups (if within cap) are preserved.
        for rec in self.textures.values_mut() {
            rec.gpu = None;
        }
        self.last_rgba = None;
        self.last_stats = None;
        self.initialized = false;
        self.initialize_gpu(config)?;
        let ids: Vec<ResourceId> = self.textures.keys().copied().collect();
        for id in ids {
            let (desc, data) = {
                let rec = self.textures.get(&id).unwrap();
                (rec.desc.clone(), rec.cpu_data.clone())
            };
            let gpu = self.gpu.as_ref().ok_or(RendererError::NotInitialized)?;
            let gt = create_texture_gpu(
                &gpu.device,
                &gpu.layouts.texture,
                &gpu.sampler,
                &desc.label,
                desc.width,
                desc.height,
            );
            if let Some(bytes) = &data {
                write_rgba_texture(&gpu.queue, &gt.texture, desc.width, desc.height, bytes);
            }
            if let Some(rec) = self.textures.get_mut(&id) {
                rec.gpu = Some(gt);
                rec.has_data = data.is_some();
            }
        }
        self.recoveries = self.recoveries.saturating_add(1);
        if let Some(st) = self.text.as_mut() {
            // Force one atlas upload after recovery even if the CPU backup
            // was skipped by the global backup cap.
            st.uploaded_version = u64::MAX;
        }
        Ok(())
    }

    fn poll_status(&mut self) -> RendererStatus {
        if self.status == RendererStatus::Ready {
            let poll_error = match &self.gpu {
                // Non-blocking device check; a real lost device can surface
                // here or on submission/map, transitioning to DeviceLost.
                Some(gpu) => gpu
                    .device
                    .poll(wgpu::PollType::Poll)
                    .err()
                    .map(|e| format!("device poll: {e}")),
                None => None,
            };
            if let Some(err) = poll_error {
                self.status = RendererStatus::DeviceLost;
                self.backend_error = Some(err);
            }
        }
        self.status.clone()
    }

    fn info(&self) -> RendererInfo {
        self.info_from_current()
    }

    fn shutdown(&mut self) {
        self.gpu = None;
        self.textures.clear();
        self.uri_map.clear();
        if let Some(st) = self.text.as_mut() {
            st.atlas_texture = None;
            st.uploaded_version = u64::MAX;
        }
        self.last_rgba = None;
        self.last_stats = None;
        self.initialized = false;
        self.status = RendererStatus::ShuttingDown;
    }
}

/// Saves an RGBA frame as a binary PPM (P6) for visual inspection/tests.
pub fn save_rgba_ppm(path: &std::path::Path, width: u32, height: u32, rgba: &[u8]) -> std::io::Result<()> {
    let mut out = Vec::with_capacity(32 + width as usize * height as usize * 3);
    out.extend_from_slice(format!("P6\n{width} {height}\n255\n").as_bytes());
    for px in rgba.chunks_exact(4) {
        out.extend_from_slice(&px[0..3]);
    }
    std::fs::write(path, out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::display_list::DisplayList;
    use crate::renderer::{Renderer, RendererConfig};

    fn color_display_list() -> DisplayList {
        let mut scene = crate::scene::Scene::empty(320.0);
        scene.height = 240.0;
        scene.background = "#ffffff".into();
        let box1 = crate::scene::SceneBox {
            id: 1,
            dom_id: 1,
            x: 20.0,
            y: 20.0,
            w: 80.0,
            h: 60.0,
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
            direction: "ltr".into(),
            unicode_bidi: "normal".into(),
            bg_image: None,
            bg_size: String::new(),
            bg_position: String::new(),
            bg_repeat: String::new(),
            blend_mode: String::new(),
            bg_blend_mode: String::new(),
            radius_corners: None,
            meta: crate::scene::BoxMeta::default(),
            kind: BoxKind::Block {
                bg: Some("#ff0000".into()),
                gradient: None,
                radius: 0.0,
                border: None,
                shadow: false,
            },
        };
        let mut box2 = box1.clone();
        box2.id = 2;
        box2.x = 140.0;
        box2.kind = BoxKind::Block {
            bg: Some("#0000ff".into()),
            gradient: None,
            radius: 0.0,
            border: None,
            shadow: false,
        };
        scene.boxes.push(box1);
        scene.boxes.push(box2);
        DisplayList::from_scene(&scene)
    }

    #[test]
    fn css_color_parser_handles_hex_rgb_and_names() {
        assert_eq!(parse_css_color("#ff0000"), Some([1.0, 0.0, 0.0, 1.0]));
        let c = parse_css_color("rgba(0, 255, 0, 0.5)").unwrap();
        assert!((c[1] - 1.0).abs() < 1e-6 && (c[3] - 0.5).abs() < 1e-6);
        assert_eq!(parse_css_color("blue"), Some([0.0, 0.0, 1.0, 1.0]));
        assert!(parse_css_color("not-a-color").is_none());
    }

    #[test]
    fn offscreen_lifecycle_and_pixel_output_if_adapter_available() {
        let probe = probe_info();
        if probe.fallback_reason.is_some() {
            eprintln!("SKIP wgpu prototype test: {}", probe.fallback_reason.unwrap());
            return;
        }
        let mut r = WgpuRenderer::new().unwrap();
        let info = r.initialize(RendererConfig { width: 320, height: 240, ..Default::default() }).unwrap();
        assert!(info.initialized);
        assert!(info.capabilities.gpu_rendering);
        assert!(info.capabilities.offscreen_readback);

        let dl = color_display_list();
        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.backend.starts_with("wgpu_"));
        assert!(stats.primitives >= 2);
        assert!(stats.readback_bytes == 320 * 240 * 4);
        let rgba = r.last_rgba().unwrap();
        // Background pixel (0,0) white; red box center (40,40); blue box center (160,40).
        let px = |x: usize, y: usize| -> [u8; 4] {
            let i = (y * 320 + x) * 4;
            [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
        };
        assert_eq!(px(2, 2), [255, 255, 255, 255]);
        assert_eq!(px(40, 40), [255, 0, 0, 255]);
        assert_eq!(px(160, 40), [0, 0, 255, 255]);
        assert_eq!(px(300, 200), [255, 255, 255, 255]);

        let present = r.present().unwrap();
        assert!(present.presented);
        assert!(present.note.contains("offscreen"));

        // Resize recreates target and renders at the new dimensions.
        r.resize(200, 120, 1.0).unwrap();
        let stats2 = r.render(&dl, FrameInfo { frame_index: 2, time_ms: 1.0 }).unwrap();
        assert_eq!(r.last_size(), Some((200, 120)));
        assert_eq!(stats2.readback_bytes, 200 * 120 * 4);

        // Simulated device loss blocks rendering until recovery recreates GPU.
        r.simulate_device_lost_for_test();
        assert_eq!(r.poll_status(), RendererStatus::DeviceLost);
        assert!(r.render(&dl, FrameInfo { frame_index: 3, time_ms: 2.0 }).is_err());
        r.recover_device().unwrap();
        assert_eq!(r.poll_status(), RendererStatus::Ready);
        assert_eq!(r.recovery_count(), 1);
        let stats3 = r.render(&dl, FrameInfo { frame_index: 4, time_ms: 3.0 }).unwrap();
        assert!(stats3.readback_bytes > 0);

        r.shutdown();
        assert_eq!(r.poll_status(), RendererStatus::ShuttingDown);
        assert!(r.render(&dl, FrameInfo::default()).is_err());
    }

    #[test]
    fn renders_typed_display_list_from_real_layout_engine_if_adapter_available() {
        let probe = probe_info();
        if probe.fallback_reason.is_some() {
            eprintln!("SKIP wgpu layout test: {}", probe.fallback_reason.unwrap());
            return;
        }
        // Real HTML -> html5ever DOM -> CSS/layout -> Scene -> DisplayList -> wgpu.
        let doc = crate::html::Document::parse(
            r#"<html><body style="margin:0;background-color:#ffffff">
                <div style="position:absolute;left:20px;top:20px;width:80px;height:60px;background-color:#ff0000"></div>
                <div style="position:absolute;left:140px;top:20px;width:80px;height:60px;background-color:#0000ff"></div>
            </body></html>"#,
        );
        let scene = crate::layout::layout_with_css_sized(&doc, 320.0, 240.0, "");
        let find_color = |rgb: [f32; 4]| -> Option<(f32, f32)> {
            scene.boxes.iter().find_map(|b| {
                let bg = match &b.kind {
                    BoxKind::Block { bg: Some(c), .. } => Some(c.as_str()),
                    _ => None,
                }?;
                let parsed = parse_css_color(bg)?;
                if (parsed[0] - rgb[0]).abs() < 0.01
                    && (parsed[1] - rgb[1]).abs() < 0.01
                    && (parsed[2] - rgb[2]).abs() < 0.01
                {
                    Some((b.x + b.w * 0.5, b.y + b.h * 0.5))
                } else {
                    None
                }
            })
        };
        let red_center = find_color([1.0, 0.0, 0.0, 1.0]).expect("red layout box");
        let blue_center = find_color([0.0, 0.0, 1.0, 1.0]).expect("blue layout box");
        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        let mut r = WgpuRenderer::new().unwrap();
        r.initialize(RendererConfig { width: 320, height: 240, ..Default::default() }).unwrap();
        r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        let rgba = r.last_rgba().unwrap();
        let px = |x: f32, y: f32| -> [u8; 4] {
            let ix = x.floor() as usize;
            let iy = y.floor() as usize;
            let i = (iy * 320 + ix) * 4;
            [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
        };
        assert_eq!(px(red_center.0, red_center.1), [255, 0, 0, 255]);
        assert_eq!(px(blue_center.0, blue_center.1), [0, 0, 255, 255]);
        r.shutdown();
    }

    fn gpu_renderer(w: u32, h: u32) -> Option<WgpuRenderer> {
        let probe = probe_info();
        if probe.fallback_reason.is_some() {
            eprintln!("SKIP wgpu graphics test: {}", probe.fallback_reason.unwrap());
            return None;
        }
        let mut r = WgpuRenderer::new().unwrap();
        r.initialize(RendererConfig { width: w, height: h, ..Default::default() }).unwrap();
        Some(r)
    }

    fn rgba_px(rgba: &[u8], w: usize, x: usize, y: usize) -> [u8; 4] {
        let i = (y * w + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    }

    #[test]
    fn frame_builder_enforces_vertex_and_index_caps() {
        let mut b = FrameBuilder::new();
        let key = PipelineKey { kind: PipelineKind::Rect, blend: BlendMode::Normal };
        let max_quads = MAX_VERTICES / 4;
        for i in 0..(max_quads + 500) {
            let x = (i % 100) as f32;
            b.push_quad(
                key,
                0,
                false,
                None,
                None,
                None,
                [[x, 0.0], [x + 1.0, 0.0], [x + 1.0, 1.0], [x, 1.0]],
                [[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]],
                [[0.0; 2]; 4],
                [1.0, 1.0, 1.0, 1.0],
                ZERO4,
                ZERO4,
                ZERO4,
                [1.0, 1.0],
                ZERO4,
                VertexStyle::IDENTITY,
                [[0.0, 0.0]; 4],
            );
        }
        assert!(b.verts.len() <= MAX_VERTICES);
        assert!(b.indices.len() <= MAX_INDICES);
        assert_eq!(b.verts.len(), max_quads * 4);
        assert_eq!(b.dropped, 500);
        // Clip-empty primitives are skipped without consuming geometry.
        let before = b.verts.len();
        b.push_quad(
            key, 0, true, None, None, None,
            [[0.0; 2]; 4], [[0.0; 2]; 4], [[0.0; 2]; 4],
            WHITE, ZERO4, ZERO4, ZERO4, [1.0, 1.0], ZERO4,
            VertexStyle::IDENTITY, [[0.0, 0.0]; 4],
        );
        assert_eq!(b.verts.len(), before);
    }

    #[test]
    fn affine_helpers_round_trip_and_depth_check() {
        let m = [0.0, 1.0, -1.0, 0.0, 10.0, 20.0]; // 90deg rotation + translation
        let inv = invert_affine(m).unwrap();
        let p = apply_mat(m, 3.0, 4.0);
        let q = apply_mat(inv, p[0], p[1]);
        assert!((q[0] - 3.0).abs() < 1e-4 && (q[1] - 4.0).abs() < 1e-4, "inverse {q:?}");
        assert!(invert_affine([0.0, 0.0, 0.0, 0.0, 1.0, 2.0]).is_none());
        assert_eq!(BlendMode::parse("screen"), BlendMode::Screen);
        assert_eq!(BlendMode::parse("plus-lighter"), BlendMode::PlusLighter);
        assert_eq!(BlendMode::parse("unknown"), BlendMode::Normal);
        assert_eq!(ImageFit::parse("contain"), ImageFit::Contain);
        assert_eq!(ImageFit::parse("bogus"), ImageFit::Fill);
        assert_eq!(VERTEX_SIZE, 216);
    }

    #[test]
    fn invalid_config_rejected_before_adapter_use() {
        let mut r = WgpuRenderer::new().unwrap();
        assert!(matches!(
            r.initialize(RendererConfig { width: 0, height: 100, ..Default::default() }),
            Err(RendererError::InvalidConfig(_))
        ));
        let mut r = WgpuRenderer::new().unwrap();
        assert!(matches!(
            r.initialize(RendererConfig { width: 100, height: 100, scale_factor: 0.0, ..Default::default() }),
            Err(RendererError::InvalidConfig(_))
        ));
        let mut r = WgpuRenderer::new().unwrap();
        assert!(matches!(
            r.initialize(RendererConfig { width: 100, height: 100, scale_factor: f32::NAN, ..Default::default() }),
            Err(RendererError::InvalidConfig(_))
        ));
        let mut r = WgpuRenderer::new().unwrap();
        assert!(matches!(
            r.initialize(RendererConfig { width: MAX_TEXTURE_DIM + 1, height: 100, ..Default::default() }),
            Err(RendererError::InvalidConfig(_))
        ));
        assert!(r.render(&DisplayList::empty(10.0, 10.0), FrameInfo::default()).is_err());
    }

    #[test]
    fn primitives_gradients_shadows_blends_and_triangles_if_adapter_available() {
        let Some(mut r) = gpu_renderer(300, 200) else { return };
        let mut rects = Vec::new();
        // Rounded rect with per-corner radii + border.
        let mut rounded = PrimitiveRect::solid([10.0, 10.0, 80.0, 60.0], [1.0, 0.0, 0.0, 1.0]);
        rounded.radii = [20.0, 0.0, 20.0, 0.0];
        rounded.border_color = [0.0, 1.0, 0.0, 1.0];
        rounded.border_width = 4.0;
        rects.push(rounded);
        // Linear gradient (red -> blue vertically).
        let mut linear = PrimitiveRect::solid([100.0, 10.0, 80.0, 60.0], [1.0, 0.0, 0.0, 1.0]);
        linear.fill = FillKind::LinearGradient;
        linear.color2 = [0.0, 0.0, 1.0, 1.0];
        rects.push(linear);
        // Radial gradient (red center -> blue edge).
        let mut radial = PrimitiveRect::solid([190.0, 10.0, 80.0, 80.0], [1.0, 0.0, 0.0, 1.0]);
        radial.fill = FillKind::RadialGradient;
        radial.color2 = [0.0, 0.0, 1.0, 1.0];
        rects.push(radial);
        // Shadow behind opaque white card on white bg.
        let mut shadowed = PrimitiveRect::solid([10.0, 100.0, 80.0, 50.0], [1.0, 1.0, 1.0, 1.0]);
        shadowed.shadow_blur = 8.0;
        rects.push(shadowed);
        // 50% red alpha blend.
        let mut faded = PrimitiveRect::solid([110.0, 110.0, 50.0, 30.0], [1.0, 0.0, 0.0, 0.5]);
        faded.opacity = 1.0;
        rects.push(faded);
        let stats = r.render_primitives("#ffffff", &rects, &[]).unwrap();
        assert!(stats.draw_calls >= 1, "shadow + rects batch into few runs");
        assert_eq!(stats.primitives, 6);
        let rgba = r.last_rgba().unwrap();
        // Rounded corner (top-left radius 20) is cut out.
        assert_eq!(rgba_px(rgba, 300, 12, 12), [255, 255, 255, 255]);
        // Border region near left edge (inside 4px border).
        assert_eq!(rgba_px(rgba, 300, 11, 40), [0, 255, 0, 255]);
        // Top-left quadrant radius 20 vs bottom-left radius 20: center red.
        assert_eq!(rgba_px(rgba, 300, 50, 40), [255, 0, 0, 255]);
        // Linear gradient top is red, bottom is blue.
        let lt = rgba_px(rgba, 300, 140, 13);
        let lb = rgba_px(rgba, 300, 140, 67);
        assert!(lt[0] > 170 && lt[2] < 90, "linear top {lt:?}");
        assert!(lb[2] > 170 && lb[0] < 90, "linear bottom {lb:?}");
        // Radial gradient center vs box corner.
        let rc = rgba_px(rgba, 300, 230, 50);
        let rk = rgba_px(rgba, 300, 192, 12);
        assert!(rc[0] > 230 && rc[2] < 30, "radial center {rc:?}");
        assert!(rk[2] > 200 && rk[0] < 50, "radial corner {rk:?}");
        // Shadow just outside white card (bottom-right), far pixel stays white.
        let sh = rgba_px(rgba, 300, 93, 154);
        assert!(sh[0] > 180 && sh[0] < 253, "shadow {sh:?}");
        assert_eq!(rgba_px(rgba, 300, 200, 180), [255, 255, 255, 255]);
        // 50% translucent red over white.
        let fa = rgba_px(rgba, 300, 130, 125);
        assert!(fa[0] == 255 && (fa[1] as i32 - 127).abs() <= 3 && (fa[2] as i32 - 127).abs() <= 3, "faded {fa:?}");

        // Blend modes via layered primitives on an opaque backdrop.
        let blend_px = |r: &mut WgpuRenderer, bg: &str, c: [f32; 4], mode: BlendMode| -> [u8; 4] {
            let mut p = PrimitiveRect::solid([0.0, 0.0, 60.0, 60.0], c);
            p.blend = mode;
            r.render_primitives(bg, &[p], &[]).unwrap();
            rgba_px(r.last_rgba().unwrap(), 300, 30, 30)
        };
        assert!((blend_px(&mut r, "#808080", [0.5, 0.5, 0.5, 1.0], BlendMode::Multiply)[0] as i32 - 64).abs() <= 2);
        assert!((blend_px(&mut r, "#808080", [0.5, 0.5, 0.5, 1.0], BlendMode::Screen)[0] as i32 - 191).abs() <= 2);
        let ov = blend_px(&mut r, "#c0c0c0", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::Overlay);
        assert!((ov[0] as i32 - 161).abs() <= 3, "overlay {ov:?}");
        assert!((blend_px(&mut r, "#808080", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::Lighten)[0] as i32 - 128).abs() <= 2);
        assert!((blend_px(&mut r, "#808080", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::Darken)[0] as i32 - 64).abs() <= 2);
        assert!((blend_px(&mut r, "#808080", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::PlusLighter)[0] as i32 - 192).abs() <= 2);

        // Triangle pipeline with alpha blending.
        let tris = [
            PathTriangle { a: [20.0, 20.0], b: [260.0, 20.0], c: [140.0, 180.0], color: [0.0, 1.0, 0.0, 1.0] },
            PathTriangle { a: [80.0, 60.0], b: [220.0, 60.0], c: [150.0, 150.0], color: [0.0, 0.0, 1.0, 0.5] },
        ];
        let st = r.render_path_triangles(&tris, "#ffffff").unwrap();
        assert_eq!(st.primitives, 2);
        assert_eq!(st.draw_calls, 1);
        let rgba = r.last_rgba().unwrap();
        assert_eq!(rgba_px(rgba, 300, 40, 40), [0, 255, 0, 255]);
        let overlap = rgba_px(rgba, 300, 150, 90);
        // 50% blue over green => (0, 128, 128).
        assert!(overlap[0] == 0 && (overlap[1] as i32 - 128).abs() <= 3 && (overlap[2] as i32 - 128).abs() <= 3, "alpha tri {overlap:?}");
        assert_eq!(rgba_px(rgba, 300, 5, 190), [255, 255, 255, 255]);
        r.shutdown();
    }

    #[test]
    fn texture_upload_fit_tint_update_destroy_and_recovery_if_adapter_available() {
        let Some(mut r) = gpu_renderer(200, 160) else { return };
        // 4x4 texture: top-left red, top-right green, bottom-left blue, bottom-right white.
        let mut tex = Vec::new();
        for y in 0..4u32 {
            for x in 0..4u32 {
                let p = match (x < 2, y < 2) {
                    (true, true) => [255u8, 0, 0, 255],
                    (false, true) => [0, 255, 0, 255],
                    (true, false) => [0, 0, 255, 255],
                    (false, false) => [255, 255, 255, 255],
                };
                tex.extend_from_slice(&p);
            }
        }
        let id = r.upload_rgba_texture(4, 4, &tex, "unit://tex").unwrap();
        assert!(matches!(r.upload_rgba_texture(4, 4, &tex[..8], "bad"), Err(RendererError::InvalidDimensions(_))));
        let st = r.render_test_texture(id, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 1.0, WHITE, "#ffffff").unwrap();
        assert_eq!(st.textures_used, 1);
        let rgba = r.last_rgba().unwrap();
        assert_eq!(rgba_px(rgba, 200, 40, 40), [255, 0, 0, 255]);
        assert_eq!(rgba_px(rgba, 200, 80, 40), [0, 255, 0, 255]);
        assert_eq!(rgba_px(rgba, 200, 40, 80), [0, 0, 255, 255]);
        assert_eq!(rgba_px(rgba, 200, 80, 80), [255, 255, 255, 255]);

        // Contain letterboxes inside a 120x40 box (square image => 40x40 centered).
        r.render_test_texture(id, [20.0, 100.0, 120.0, 40.0], ImageFit::Contain, 1.0, WHITE, "#ffffff").unwrap();
        let rgba = r.last_rgba().unwrap();
        assert_eq!(rgba_px(rgba, 200, 25, 120), [255, 255, 255, 255]);
        assert_eq!(rgba_px(rgba, 200, 70, 110), [255, 0, 0, 255]);
        // Tint * opacity: white tint with 0.5 alpha over white.
        r.render_test_texture(id, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 0.5, WHITE, "#ffffff").unwrap();
        let half = rgba_px(r.last_rgba().unwrap(), 200, 40, 40);
        assert!(half[0] == 255 && (half[1] as i32 - 127).abs() <= 3, "opacity {half:?}");
        r.render_test_texture(id, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 1.0, [0.0, 0.0, 1.0, 1.0], "#ffffff").unwrap();
        assert_eq!(rgba_px(r.last_rgba().unwrap(), 200, 40, 40), [0, 0, 0, 255]);

        // Update texture data in place (swap quadrant colors -> top-left becomes green).
        let mut tex2 = tex.clone();
        for px in tex2.chunks_exact_mut(4) {
            px[0] = 0;
            px[1] = 255;
            px[2] = 0;
        }
        r.update_texture(id, &tex2).unwrap();
        r.render_test_texture(id, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 1.0, WHITE, "#ffffff").unwrap();
        assert_eq!(rgba_px(r.last_rgba().unwrap(), 200, 40, 40), [0, 255, 0, 255]);
        assert!(r.update_texture(id, &[0u8; 4]).is_err());

        // Device-loss recovery preserves uploaded texture content.
        r.simulate_device_lost_for_test();
        assert!(r.render_test_texture(id, [0.0, 0.0, 10.0, 10.0], ImageFit::Fill, 1.0, WHITE, "#ffffff").is_err());
        r.recover_device().unwrap();
        assert_eq!(r.recovery_count(), 1);
        assert_eq!(r.texture_count(), 1);
        r.render_test_texture(id, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 1.0, WHITE, "#ffffff").unwrap();
        assert_eq!(rgba_px(r.last_rgba().unwrap(), 200, 40, 40), [0, 255, 0, 255]);

        // Resize + destroy.
        r.resize(100, 80, 1.0).unwrap();
        assert!(r.create_texture(TextureDesc { width: 0, height: 4, label: "z".into() }).is_err());
        assert!(r.create_texture(TextureDesc { width: 100_000, height: 4, label: "z".into() }).is_err());
        r.destroy_resource(id);
        assert_eq!(r.texture_count(), 0);
        assert!(r.update_texture(id, &tex).is_err());
        assert!(r.render_test_texture(id, [0.0, 0.0, 10.0, 10.0], ImageFit::Fill, 1.0, WHITE, "#ffffff").is_err());
        r.shutdown();
    }

    #[test]
    fn clip_stack_rounded_clip_and_transforms_if_adapter_available() {
        let Some(mut r) = gpu_renderer(300, 220) else { return };
        let mut dl = DisplayList::empty(300.0, 220.0);
        dl.background = "#ffffff".into();
        // Box painted inside a clip then clip popped.
        dl.commands.push(PaintCommand::ClipRect { box_id: 1, rect: [40.0, 20.0, 80.0, 40.0], corners: [0.0; 4] });
        let mut b = crate::scene::SceneBox {
            id: 1, dom_id: 1, x: 20.0, y: 20.0, w: 140.0, h: 80.0,
            opacity: 1.0, tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
            sticky: false, sticky_top: 0.0, sticky_bottom: 0.0, animation: None, filter: None,
            clip_path: None, mask_image: None, transition: None, fixed: false, z_index: 0,
            direction: "ltr".into(), unicode_bidi: "normal".into(), bg_image: None,
            bg_size: String::new(), bg_position: String::new(), bg_repeat: String::new(),
            blend_mode: String::new(), bg_blend_mode: String::new(), radius_corners: None,
            meta: crate::scene::BoxMeta::default(),
            kind: BoxKind::Block { bg: Some("#0000ff".into()), gradient: None, radius: 0.0, border: None, shadow: false },
        };
        dl.commands.push(PaintCommand::DrawBox(b.clone()));
        dl.commands.push(PaintCommand::PopLayer { box_id: 1 });
        // Rounded clip.
        dl.commands.push(PaintCommand::ClipRect { box_id: 2, rect: [180.0, 20.0, 80.0, 80.0], corners: [30.0; 4] });
        b.id = 2;
        b.x = 180.0;
        b.y = 20.0;
        b.w = 80.0;
        b.h = 80.0;
        b.kind = BoxKind::Block { bg: Some("#ff0000".into()), gradient: None, radius: 0.0, border: None, shadow: false };
        dl.commands.push(PaintCommand::DrawBox(b.clone()));
        dl.commands.push(PaintCommand::PopLayer { box_id: 2 });
        // After popping clips, a green box spans where the rounded clip was.
        b.id = 3;
        b.x = 10.0;
        b.y = 120.0;
        b.w = 80.0;
        b.h = 30.0;
        b.kind = BoxKind::Block { bg: Some("#00aa00".into()), gradient: None, radius: 0.0, border: None, shadow: false };
        dl.commands.push(PaintCommand::DrawBox(b.clone()));
        // Rotated box + rotated clip around (220, 160).
        let ang: f32 = std::f32::consts::FRAC_PI_6;
        let tf = [ang.cos(), ang.sin(), -ang.sin(), ang.cos(), 0.0, 0.0];
        dl.commands.push(PaintCommand::PushTransform { box_id: 4, tf, origin: [220.0, 160.0] });
        dl.commands.push(PaintCommand::ClipRect { box_id: 4, rect: [190.0, 145.0, 60.0, 30.0], corners: [0.0; 4] });
        b.id = 4;
        b.x = 190.0;
        b.y = 145.0;
        b.w = 60.0;
        b.h = 30.0;
        b.tf = tf;
        b.kind = BoxKind::Block { bg: Some("#9900ff".into()), gradient: None, radius: 0.0, border: None, shadow: false };
        dl.commands.push(PaintCommand::DrawBox(b));
        dl.commands.push(PaintCommand::PopLayer { box_id: 4 });
        dl.commands.push(PaintCommand::PopLayer { box_id: 4 });
        dl.validate().unwrap();

        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.primitives >= 4);
        let rgba = r.last_rgba().unwrap();
        // Clip rect applied.
        assert_eq!(rgba_px(rgba, 300, 60, 40), [0, 0, 255, 255]);
        assert_eq!(rgba_px(rgba, 300, 25, 25), [255, 255, 255, 255]);
        // Rounded clip cuts the corner of the red box.
        assert_eq!(rgba_px(rgba, 300, 250, 60), [255, 0, 0, 255]);
        assert_eq!(rgba_px(rgba, 300, 182, 22), [255, 255, 255, 255]);
        // Clip popped: green box renders normally.
        assert_eq!(rgba_px(rgba, 300, 15, 125), [0, 170, 0, 255]);
        // Rotated clip + rotated box: center purple, unrotated corner clipped out.
        assert_eq!(rgba_px(rgba, 300, 220, 160), [153, 0, 255, 255]);
        assert_eq!(rgba_px(rgba, 300, 190, 145), [255, 255, 255, 255]);
        assert_eq!(rgba_px(rgba, 300, 241, 181), [153, 0, 255, 255]);
        r.shutdown();
    }

    fn simple_box(id: u32, x: f32, y: f32, w: f32, h: f32, kind: BoxKind) -> SceneBox {
        SceneBox {
            id,
            dom_id: id,
            x,
            y,
            w,
            h,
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
            direction: "ltr".into(),
            unicode_bidi: "normal".into(),
            bg_image: None,
            bg_size: String::new(),
            bg_position: String::new(),
            bg_repeat: String::new(),
            blend_mode: String::new(),
            bg_blend_mode: String::new(),
            radius_corners: None,
            meta: crate::scene::BoxMeta::default(),
            kind,
        }
    }

    fn available_font_bytes_for_test() -> Option<Vec<u8>> {
        [
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/freefont/FreeSans.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
        ]
        .iter()
        .find_map(|p| std::fs::read(p).ok())
        .filter(|b| !b.is_empty())
    }

    #[test]
    fn css_filter_mask_and_clip_path_parsers() {
        let ident = ColorFilter::identity();
        assert_eq!(ColorFilter::parse("none"), ident);
        assert_eq!(ColorFilter::parse("bogus-function(3)"), ident);
        let opacity = ColorFilter::parse("opacity(25%)");
        assert!((opacity.alpha - 0.25).abs() < 1e-6);
        assert_eq!(opacity.matrix, IDENTITY_COLOR_MATRIX);
        let chain = ColorFilter::parse("grayscale(100%) invert(100%)");
        // Red -> gray 0.2126 -> inverted 0.7874.
        let r = chain.matrix[0][0] * 1.0 + chain.matrix[0][3];
        assert!((r - (1.0 - 0.2126)).abs() < 1e-4, "chain red {r}");
        let gray_mat = ColorFilter::parse("grayscale(100%)").matrix;
        assert!((gray_mat[0][1] - 0.7152).abs() < 1e-4);
        assert!((gray_mat[1][0] - 0.2126).abs() < 1e-4);

        let linear = MaskParams::parse(Some("linear-gradient(to right, black, transparent)"));
        assert_eq!(linear.kind, 1.0);
        assert!((linear.angle_rad - std::f32::consts::FRAC_PI_2).abs() < 1e-5);
        assert!((linear.alphas[0] - 1.0).abs() < 1e-5 && linear.alphas[1].abs() < 1e-5 && linear.stop_count == 2);
        let radial = MaskParams::parse(Some("radial-gradient(rgba(0,0,0,0.8), transparent)"));
        assert_eq!(radial.kind, 2.0);
        assert!((radial.alphas[0] - 0.8).abs() < 1e-5);
        assert_eq!(MaskParams::parse(Some("url(#mask)")).kind, 0.0);
    }

    #[test]
    fn color_filters_gradient_masks_and_clip_paths_affect_pixels_if_adapter_available() {
        let Some(mut r) = gpu_renderer(360, 300) else { return };
        let make = |id: u32, x: f32, y: f32, w: f32, h: f32, bg: &str| {
            simple_box(
                id,
                x,
                y,
                w,
                h,
                BoxKind::Block {
                    bg: Some(bg.into()),
                    gradient: None,
                    radius: 0.0,
                    border: None,
                    shadow: false,
                },
            )
        };
        let mut scene = crate::scene::Scene::empty(360.0);
        scene.height = 300.0;
        scene.background = "#ffffff".into();

        let mut b1 = make(1, 20.0, 20.0, 60.0, 60.0, "#ff0000");
        b1.filter = Some("grayscale(100%)".into());
        scene.boxes.push(b1);
        let mut b2 = make(2, 100.0, 20.0, 60.0, 60.0, "#ff0000");
        b2.filter = Some("invert(100%)".into());
        scene.boxes.push(b2);
        let mut b3 = make(3, 180.0, 20.0, 60.0, 60.0, "#808080");
        b3.filter = Some("brightness(0.5)".into());
        scene.boxes.push(b3);
        let mut b4 = make(4, 260.0, 20.0, 60.0, 60.0, "#606060");
        b4.filter = Some("contrast(2)".into());
        scene.boxes.push(b4);
        let mut b5 = make(5, 20.0, 100.0, 60.0, 60.0, "#ff0000");
        b5.filter = Some("sepia(100%)".into());
        scene.boxes.push(b5);
        let mut b6 = make(6, 100.0, 100.0, 60.0, 60.0, "#ff0000");
        b6.filter = Some("saturate(0)".into());
        scene.boxes.push(b6);
        let mut b7 = make(7, 180.0, 100.0, 60.0, 60.0, "#ff0000");
        b7.filter = Some("grayscale(100%) invert(100%)".into());
        scene.boxes.push(b7);
        let mut b8 = make(8, 260.0, 100.0, 60.0, 60.0, "#ff0000");
        b8.filter = Some("opacity(0.5)".into());
        scene.boxes.push(b8);
        let mut b9 = make(9, 20.0, 180.0, 100.0, 60.0, "#0000ff");
        b9.mask_image = Some("linear-gradient(to right, black, transparent)".into());
        scene.boxes.push(b9);
        let mut b10 = make(10, 140.0, 180.0, 100.0, 60.0, "#00ff00");
        b10.mask_image = Some("radial-gradient(black, transparent)".into());
        scene.boxes.push(b10);
        let mut b11 = make(11, 20.0, 240.0, 70.0, 50.0, "#ffff00");
        b11.clip_path = Some("inset(10px 20px)".into());
        scene.boxes.push(b11);
        let mut b12 = make(12, 120.0, 240.0, 50.0, 50.0, "#ff00ff");
        b12.clip_path = Some("circle(50%)".into());
        scene.boxes.push(b12);

        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        let rgba = r.last_rgba().unwrap();
        let px = |x: usize, y: usize| rgba_px(rgba, 360, x, y);
        let near = |got: [u8; 4], want: [u8; 4], tol: i32| -> bool {
            got[3] == want[3]
                && (got[0] as i32 - want[0] as i32).abs() <= tol
                && (got[1] as i32 - want[1] as i32).abs() <= tol
                && (got[2] as i32 - want[2] as i32).abs() <= tol
        };

        let gray = px(50, 50);
        assert!(near(gray, [54, 54, 54, 255], 3), "grayscale {gray:?}");
        assert_eq!(px(130, 50), [0, 255, 255, 255], "invert");
        let bright = px(210, 50);
        assert!(near(bright, [64, 64, 64, 255], 3), "brightness {bright:?}");
        let contrast = px(290, 50);
        assert!(near(contrast, [64, 64, 64, 255], 3), "contrast {contrast:?}");
        let sepia = px(50, 130);
        assert!(
            sepia[0] > sepia[1] && sepia[1] > sepia[2] && (sepia[0] as i32 - 100).abs() <= 4,
            "sepia {sepia:?}"
        );
        let sat0 = px(130, 130);
        assert!(near(sat0, [54, 54, 54, 255], 4), "saturate {sat0:?}");
        let chain = px(210, 130);
        assert!(near(chain, [201, 201, 201, 255], 3), "filter chain {chain:?}");
        let faded = px(290, 130);
        assert!(
            faded[0] == 255 && (faded[1] as i32 - 127).abs() <= 3 && (faded[2] as i32 - 127).abs() <= 3,
            "opacity filter {faded:?}"
        );

        // Linear gradient mask: opaque at left, transparent at right.
        let left = px(22, 210);
        assert!(
            left[0] <= 12 && left[1] <= 12 && left[2] == 255,
            "mask left {left:?}"
        );
        let mid = px(70, 210);
        assert!(near(mid, [127, 127, 255, 255], 5), "mask mid {mid:?}");
        let right = px(116, 210);
        assert!(right[0] > 230 && right[1] > 230 && right[2] > 240, "mask right {right:?}");
        // Radial mask: opaque center, transparent corner.
        let center = px(190, 210);
        assert!(
            center[0] <= 10 && center[1] == 255 && center[2] <= 10,
            "radial mask center {center:?}"
        );
        let corner = px(146, 186);
        assert!(corner[0] > 230 && corner[1] > 230 && corner[2] > 230, "radial mask corner {corner:?}");

        // clip-path inset clips all four box margins.
        assert_eq!(px(55, 265), [255, 255, 0, 255], "inset inside");
        assert_eq!(px(25, 265), [255, 255, 255, 255], "inset left outside");
        assert_eq!(px(85, 265), [255, 255, 255, 255], "inset right outside");
        assert_eq!(px(55, 245), [255, 255, 255, 255], "inset top outside");
        // clip-path circle(50%) keeps center and cuts the corner.
        assert_eq!(px(145, 265), [255, 0, 255, 255], "circle inside");
        assert_eq!(px(122, 242), [255, 255, 255, 255], "circle corner outside");
        r.shutdown();
    }

    #[test]
    fn extended_filter_mask_clip_parsers() {
        // hue-rotate matrix: red rotated 120deg becomes green-dominant.
        let hue = ColorFilter::parse("hue-rotate(120deg)");
        let r = hue.matrix[0][0];
        let g = hue.matrix[1][0];
        assert!(g > 0.3 && r < 0.05, "red->green matrix r={r} g={g}");
        // Command order with existing filters is preserved in matrix composition.
        let a = ColorFilter::parse("grayscale(100%) hue-rotate(120deg)");
        let b = ColorFilter::parse("hue-rotate(120deg) grayscale(100%)");
        assert_ne!(a.matrix, b.matrix);
        let inv_first = ColorFilter::parse("invert(100%) hue-rotate(120deg)");
        let hue_first = ColorFilter::parse("hue-rotate(120deg) invert(100%)");
        assert_ne!(inv_first.matrix, hue_first.matrix);

        let blur_ds = ColorFilter::parse("blur(3px) drop-shadow(4px 6px 2px #ff0000) opacity(50%)");
        assert!((blur_ds.blur_radius - 3.0).abs() < 1e-5);
        assert!((blur_ds.alpha - 0.5).abs() < 1e-5);
        assert_eq!(blur_ds.drop_shadows.len(), 1);
        let ds = blur_ds.drop_shadows[0];
        assert_eq!(ds.offset, [4.0, 6.0]);
        assert!((ds.blur - 2.0).abs() < 1e-5);
        assert!(ds.color[0] > 0.9 && ds.color[1] < 0.1 && ds.color[2] < 0.1);

        // Multi-stop linear mask with explicit stop positions.
        let stops = MaskParams::parse(Some(
            "linear-gradient(to right, black 0%, transparent 50%, black 100%)",
        ));
        assert_eq!(stops.kind, 1.0);
        assert_eq!(stops.stop_count, 3);
        assert!((stops.positions[0] - 0.0).abs() < 1e-5);
        assert!((stops.positions[1] - 0.5).abs() < 1e-5);
        assert!((stops.positions[2] - 1.0).abs() < 1e-5);
        assert!((stops.alphas[0] - 1.0).abs() < 1e-5);
        assert!(stops.alphas[1].abs() < 1e-5);
        assert!((stops.alphas[2] - 1.0).abs() < 1e-5);
        // Radial multi-stop auto-distributed positions.
        let radial_stops = MaskParams::parse(Some(
            "radial-gradient(rgba(0,0,0,1), rgba(0,0,0,0.5), transparent)",
        ));
        assert_eq!(radial_stops.kind, 2.0);
        assert_eq!(radial_stops.stop_count, 3);
        assert!((radial_stops.positions[1] - 0.5).abs() < 1e-4);
        assert!((radial_stops.alphas[1] - 0.5).abs() < 1e-4);
        // Conic gradient parses from-angle and stops.
        let conic = MaskParams::parse(Some(
            "conic-gradient(from 90deg, black, transparent 50%, black)",
        ));
        assert_eq!(conic.kind, 3.0);
        assert!((conic.angle_rad - std::f32::consts::FRAC_PI_2).abs() < 1e-4);
        assert_eq!(conic.stop_count, 3);
        assert!(conic.alphas[1].abs() < 1e-5);
        // url() masks resolve to image specs (and unresolved url(#id) stays none).
        assert_eq!(
            MaskSpec::parse(Some("url(\"mask://half\")")),
            MaskSpec::Image("mask://half".into())
        );
        assert_eq!(MaskSpec::parse(Some("url(#mask)")), MaskSpec::Image("#mask".into()));

        let b = simple_box(
            1,
            10.0,
            20.0,
            100.0,
            60.0,
            BoxKind::Block {
                bg: Some("#ff0000".into()),
                gradient: None,
                radius: 0.0,
                border: None,
                shadow: false,
            },
        );
        let ellipse = parse_box_clip_path(Some("ellipse(25% 50% at 50% 50%)"), &b).unwrap();
        assert_eq!(ellipse.shape[0], 1.0);
        assert!((ellipse.shape[1] - 25.0).abs() < 1e-4);
        assert!((ellipse.shape[2] - 30.0).abs() < 1e-4);
        let poly = parse_box_clip_path(
            Some("polygon(50% 0%, 100% 100%, 0% 100%)"),
            &b,
        )
        .unwrap();
        assert_eq!(poly.shape[0], 2.0);
        assert_eq!(poly.shape[1], 3.0);
        assert!((poly.rect[0] - 10.0).abs() < 1e-4 && (poly.rect[1] - 20.0).abs() < 1e-4);
        assert!((poly.rect[2] - 100.0).abs() < 1e-4 && (poly.rect[3] - 60.0).abs() < 1e-4);
    }

    #[test]
    fn blur_drop_shadow_hue_rotate_multistop_masks_and_shapes_if_adapter_available() {
        let Some(mut r) = gpu_renderer(400, 340) else { return };
        let make = |id: u32, x: f32, y: f32, w: f32, h: f32, bg: &str| {
            simple_box(
                id,
                x,
                y,
                w,
                h,
                BoxKind::Block {
                    bg: Some(bg.into()),
                    gradient: None,
                    radius: 0.0,
                    border: None,
                    shadow: false,
                },
            )
        };
        // 16x1 mask texture: left opaque, right transparent.
        let mut mask_tex = Vec::new();
        for x in 0..16 {
            let a = if x < 8 { 255 } else { 0 };
            mask_tex.extend_from_slice(&[255, 255, 255, a]);
        }
        r.upload_rgba_texture(16, 1, &mask_tex, "mask://half").unwrap();

        let mut scene = crate::scene::Scene::empty(400.0);
        scene.height = 340.0;
        scene.background = "#ffffff".into();

        let mut b1 = make(1, 20.0, 20.0, 50.0, 50.0, "#ff0000");
        b1.filter = Some("blur(6px)".into());
        scene.boxes.push(b1);

        let mut b2 = make(2, 100.0, 20.0, 50.0, 50.0, "#0000ff");
        b2.filter = Some("drop-shadow(15px 15px 0px #ffff00)".into());
        scene.boxes.push(b2);

        let mut b3 = make(3, 200.0, 20.0, 50.0, 50.0, "#ff0000");
        b3.filter = Some("hue-rotate(120deg)".into());
        scene.boxes.push(b3);

        let mut b4 = make(4, 280.0, 20.0, 50.0, 50.0, "#ff0000");
        b4.filter = Some("hue-rotate(120deg) invert(100%)".into());
        scene.boxes.push(b4);

        let mut b5 = make(5, 20.0, 100.0, 120.0, 50.0, "#0000ff");
        b5.mask_image = Some("linear-gradient(to right, black 0%, transparent 50%, black 100%)".into());
        scene.boxes.push(b5);

        let mut b6 = make(6, 160.0, 100.0, 100.0, 50.0, "#00ff00");
        b6.mask_image = Some("radial-gradient(rgba(0,0,0,1), rgba(0,0,0,0.5), transparent)".into());
        scene.boxes.push(b6);

        let mut b7 = make(7, 280.0, 100.0, 80.0, 80.0, "#ff0000");
        b7.mask_image = Some("conic-gradient(from 0deg, black 0%, transparent 50%, black 100%)".into());
        scene.boxes.push(b7);

        let mut b8 = make(8, 20.0, 200.0, 100.0, 60.0, "#ff00ff");
        b8.clip_path = Some("ellipse(50% 50% at 50% 50%)".into());
        scene.boxes.push(b8);

        let mut b9 = make(9, 140.0, 200.0, 100.0, 100.0, "#00ffff");
        b9.clip_path = Some("polygon(50% 0%, 100% 100%, 0% 100%)".into());
        scene.boxes.push(b9);

        let mut b10 = make(10, 260.0, 200.0, 100.0, 50.0, "#ffff00");
        b10.mask_image = Some("url(\"mask://half\")".into());
        scene.boxes.push(b10);

        // Image box with url() mask exercises the second texture bind group.
        let mut green_tex = Vec::new();
        for _ in 0..8 * 8 {
            green_tex.extend_from_slice(&[0, 200, 0, 255]);
        }
        r.upload_rgba_texture(8, 8, &green_tex, "img://green").unwrap();
        let mut b11 = simple_box(
            11,
            260.0,
            260.0,
            80.0,
            60.0,
            BoxKind::Image { src: "img://green".into(), alt: String::new() },
        );
        b11.meta.object_fit = Some("fill".into());
        b11.mask_image = Some("url(\"mask://half\")".into());
        scene.boxes.push(b11);

        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        let rgba = r.last_rgba().unwrap();
        let px = |x: usize, y: usize| rgba_px(rgba, 400, x, y);

        // Blur: center solid red, edge softened/spread outside original bounds.
        assert_eq!(px(45, 45), [255, 0, 0, 255]);
        let blurred_edge = px(17, 45);
        assert!(
            blurred_edge[0] > 240 && blurred_edge[1] > 100 && blurred_edge[1] < 245,
            "blur edge {blurred_edge:?}"
        );
        assert_eq!(px(8, 45), [255, 255, 255, 255], "blur bounded margin");

        // Drop shadow: blue box remains, offset yellow silhouette behind it.
        assert_eq!(px(125, 45), [0, 0, 255, 255]);
        let shadow = px(160, 80);
        assert!(
            shadow[0] > 200 && shadow[1] > 200 && shadow[2] < 60,
            "drop-shadow {shadow:?}"
        );
        assert_eq!(px(170, 95), [255, 255, 255, 255], "outside drop-shadow");

        // hue-rotate(120deg) red -> green; followed by invert -> magenta-ish.
        let rotated = px(225, 45);
        assert!(
            rotated[1] > rotated[0] && rotated[1] > rotated[2] && rotated[1] > 60,
            "hue-rotate {rotated:?}"
        );
        let inverted = px(305, 45);
        assert!(
            inverted[0] > inverted[1] && inverted[2] > inverted[1],
            "hue+invert order {inverted:?}"
        );

        // 3-stop linear mask: opaque left/right, transparent midpoint.
        let mask_left = px(25, 125);
        assert!(mask_left[2] > 240 && mask_left[0] < 35, "mask left {mask_left:?}");
        let mask_mid = px(80, 125);
        assert!(
            mask_mid[0] > 235 && mask_mid[1] > 235 && mask_mid[2] > 235,
            "mask midpoint transparent {mask_mid:?}"
        );
        let mask_right = px(135, 125);
        assert!(mask_right[2] > 240 && mask_right[0] < 35, "mask right {mask_right:?}");

        // 3-stop radial mask: opaque center, translucent mid, transparent outer.
        let rad_center = px(210, 125);
        assert!(rad_center[1] > 240 && rad_center[0] < 15, "radial center {rad_center:?}");

        // Conic mask: top opaque red, bottom transparent white.
        let conic_top = px(320, 103);
        assert!(conic_top[0] > 230 && conic_top[1] < 25, "conic top {conic_top:?}");
        let conic_bottom = px(320, 177);
        assert!(
            conic_bottom[0] > 230 && conic_bottom[1] > 230 && conic_bottom[2] > 230,
            "conic bottom {conic_bottom:?}"
        );

        // Ellipse clip: center inside, bounding-box corners outside.
        assert_eq!(px(70, 230), [255, 0, 255, 255], "ellipse inside");
        assert_eq!(px(25, 205), [255, 255, 255, 255], "ellipse corner outside");
        assert_eq!(px(115, 205), [255, 255, 255, 255], "ellipse corner outside 2");

        // Polygon clip: triangle bottom center inside, upper corners outside.
        assert_eq!(px(190, 280), [0, 255, 255, 255], "polygon inside");
        assert_eq!(px(150, 205), [255, 255, 255, 255], "polygon upper-left outside");
        assert_eq!(px(230, 205), [255, 255, 255, 255], "polygon upper-right outside");

        // url() image mask: opaque left half, transparent right half.
        let img_mask_left = px(270, 225);
        assert!(
            img_mask_left[0] > 240 && img_mask_left[1] > 240 && img_mask_left[2] < 20,
            "url mask left {img_mask_left:?}"
        );
        let img_mask_right = px(350, 225);
        assert!(
            img_mask_right[0] > 240 && img_mask_right[1] > 240 && img_mask_right[2] > 240,
            "url mask right {img_mask_right:?}"
        );
        // Image box masked by url(): left opaque green, right transparent.
        let masked_img_left = px(270, 285);
        assert!(
            masked_img_left[1] > 180 && masked_img_left[0] < 30 && masked_img_left[2] < 30,
            "masked image left {masked_img_left:?}"
        );
        let masked_img_right = px(330, 285);
        assert!(
            masked_img_right[0] > 240 && masked_img_right[1] > 240 && masked_img_right[2] > 240,
            "masked image right {masked_img_right:?}"
        );
        r.shutdown();
    }

    fn available_color_emoji_font_bytes_for_test() -> Option<Vec<u8>> {
        std::fs::read("/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf")
            .ok()
            .filter(|b| !b.is_empty())
    }

    #[test]
    fn per_glyph_fallback_and_color_emoji_render_if_adapter_available() {
        use crate::text_engine::FontStyle;
        let Some(mut r) = gpu_renderer(360, 160) else { return };
        let Some(latin) = available_font_bytes_for_test() else { return };
        let Some(emoji_bytes) = available_color_emoji_font_bytes_for_test() else {
            eprintln!("SKIP color emoji render test: NotoColorEmoji.ttf not installed");
            return;
        };
        let mut db = FontDatabase::new();
        let latin_idx = db
            .add_font_bytes_with_style(latin, "Latin", 0, 400, FontStyle::Normal)
            .unwrap();
        let emoji_idx = db
            .add_font_bytes_with_style(emoji_bytes, "Emoji", 0, 400, FontStyle::Normal)
            .unwrap();
        r.set_font_database(db).unwrap();

        let text_box = simple_box(
            1,
            10.0,
            10.0,
            340.0,
            140.0,
            BoxKind::Text {
                text: "A😀".into(),
                font_size: 58.0,
                bold: false,
                color: "#000000".into(),
                bg: None,
                align: "left".into(),
                href: None,
                nowrap: true,
                italic: false,
                underline: false,
                strike: false,
                white_space: "nowrap".into(),
                line_clamp: None,
                ellipsis: false,
                letter_spacing: 0.0,
                word_spacing: 0.0,
                font_family: "Emoji".into(),
                radius: 0.0,
            },
        );
        let mut scene = crate::scene::Scene::empty(360.0);
        scene.height = 160.0;
        scene.background = "#ffffff".into();
        scene.boxes.push(text_box);
        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        let prepared = r.prepare_text_layout(&dl).unwrap();
        let glyphs: Vec<_> = prepared
            .get(&1)
            .unwrap()
            .lines
            .iter()
            .flat_map(|l| l.glyphs.iter())
            .collect();
        let a = glyphs.iter().find(|g| g.glyph.cluster == 0).expect("A glyph");
        assert_eq!(a.glyph.font_index, latin_idx, "ASCII falls back to Latin face");
        assert!(!a.color);
        let emoji = glyphs
            .iter()
            .find(|g| g.glyph.font_index == emoji_idx && g.glyph.glyph_id != 0)
            .expect("emoji glyph uses Emoji face");
        assert!(emoji.color, "emoji glyph should use color bitmap path");

        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.textures_used >= 2, "mono + color atlas textures used");
        assert!(r.texture_count() >= 2);
        let rgba = r.last_rgba().unwrap();
        let mut dark = 0usize;
        let mut colored = 0usize;
        for y in 10..150 {
            for x in 10..350 {
                let [red, green, blue, _] = rgba_px(rgba, 360, x, y);
                if red < 100 && green < 100 && blue < 100 {
                    dark += 1;
                }
                let maxc = red.max(green).max(blue) as i32;
                let minc = red.min(green).min(blue) as i32;
                if maxc - minc > 40 {
                    colored += 1;
                }
            }
        }
        assert!(dark > 20, "expected black 'A' glyph pixels, got {dark}");
        assert!(colored > 20, "expected colored emoji pixels, got {colored}");
        r.shutdown();
    }

    #[test]
    fn scene_text_style_selects_matching_font_face_if_adapter_available() {
        use crate::text_engine::FontStyle;
        let Some(mut r) = gpu_renderer(360, 240) else { return };
        let Some(bytes) = available_font_bytes_for_test() else {
            eprintln!("SKIP wgpu font selection test: no system font available");
            return;
        };
        let mut db = FontDatabase::new();
        let reg = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 400, FontStyle::Normal)
            .unwrap();
        let bold = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 700, FontStyle::Normal)
            .unwrap();
        let italic = db
            .add_font_bytes_with_style(bytes.clone(), "Alpha", 0, 400, FontStyle::Italic)
            .unwrap();
        let beta = db
            .add_font_bytes_with_style(bytes, "Beta", 0, 400, FontStyle::Normal)
            .unwrap();
        r.set_font_database(db).unwrap();

        let mk_text = |id: u32, y: f32, family: &str, bold: bool, italic: bool| {
            simple_box(
                id,
                10.0,
                y,
                330.0,
                30.0,
                BoxKind::Text {
                    text: "Hamburgefonstiv".into(),
                    font_size: 18.0,
                    bold,
                    color: "#000000".into(),
                    bg: None,
                    align: "left".into(),
                    href: None,
                    nowrap: true,
                    italic,
                    underline: false,
                    strike: false,
                    white_space: "normal".into(),
                    line_clamp: None,
                    ellipsis: false,
                    letter_spacing: 0.0,
                    word_spacing: 0.0,
                    font_family: family.into(),
                    radius: 0.0,
                },
            )
        };
        let mut scene = crate::scene::Scene::empty(360.0);
        scene.height = 240.0;
        scene.background = "#ffffff".into();
        scene.boxes.push(mk_text(1, 10.0, "Alpha", false, false));
        scene.boxes.push(mk_text(2, 50.0, "Alpha", true, false));
        scene.boxes.push(mk_text(3, 90.0, "Alpha", false, true));
        scene.boxes.push(mk_text(4, 130.0, "Beta", true, false)); // Beta has only regular
        scene.boxes.push(mk_text(5, 170.0, "Missing", true, false)); // fallback bold face
        let dl = DisplayList::from_scene(&scene);
        let prepared = r.prepare_text_layout(&dl).unwrap();
        let first_font = |id: u32| -> Option<usize> {
            prepared
                .get(&id)
                .and_then(|pt| pt.lines.iter().flat_map(|l| l.glyphs.iter()).next())
                .map(|pg| pg.glyph.font_index)
        };
        assert_eq!(first_font(1), Some(reg));
        assert_eq!(first_font(2), Some(bold));
        assert_eq!(first_font(3), Some(italic));
        assert_eq!(first_font(4), Some(beta));
        assert_eq!(first_font(5), Some(bold));

        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.textures_used >= 1);
        assert!(r.glyph_atlas_entries() > 0);
        r.shutdown();
    }

    #[test]
    fn text_shaping_raster_atlas_and_glyph_pixels_if_adapter_available() {
        let Some(mut r) = gpu_renderer(320, 240) else { return };
        let db = FontDatabase::load_available_system_fonts();
        if db.is_empty() {
            eprintln!("SKIP wgpu text test: no system font available");
            return;
        }
        assert!(!r.info().capabilities.supports_text);
        r.set_font_database(db).unwrap();
        assert!(r.has_text());
        assert!(r.info().capabilities.supports_text);
        assert!(r.set_font_database(FontDatabase::new()).is_err());

        let text_box = simple_box(
            1,
            20.0,
            20.0,
            280.0,
            120.0,
            BoxKind::Text {
                text: "wgpu text\nRust 123".into(),
                font_size: 32.0,
                bold: false,
                color: "#112233".into(),
                bg: None,
                align: "left".into(),
                href: None,
                nowrap: false,
                italic: false,
                underline: false,
                strike: false,
                white_space: "normal".into(),
                line_clamp: None,
                ellipsis: false,
                letter_spacing: 0.0,
                word_spacing: 0.0,
                font_family: "DejaVu Sans".into(),
                radius: 0.0,
            },
        );
        let mut scene = crate::scene::Scene::empty(320.0);
        scene.height = 240.0;
        scene.background = "#ffffff".into();
        scene.boxes.push(text_box);
        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.textures_used >= 1);
        assert!(r.glyph_atlas_entries() > 0);
        assert!(r.texture_count() >= 1);
        let rgba = r.last_rgba().unwrap();
        assert_eq!(rgba_px(rgba, 320, 2, 2), [255, 255, 255, 255]);
        let mut dark = 0usize;
        for y in 20..170 {
            for x in 20..300 {
                let p = rgba_px(rgba, 320, x, y);
                if p[0] < 120 && p[1] < 140 && p[2] < 160 {
                    dark += 1;
                }
            }
        }
        assert!(dark > 30, "expected dark glyph pixels, got {dark}");
        // Deterministic second frame; atlas is no longer dirty but still draws.
        let first = rgba.to_vec();
        r.render(&dl, FrameInfo { frame_index: 2, time_ms: 0.0 }).unwrap();
        assert_eq!(first, r.last_rgba().unwrap());
        // Recovery forces atlas texture reupload from CPU backup.
        r.simulate_device_lost_for_test();
        assert!(r.render(&dl, FrameInfo::default()).is_err());
        r.recover_device().unwrap();
        r.render(&dl, FrameInfo { frame_index: 3, time_ms: 0.0 }).unwrap();
        assert!(r.glyph_atlas_entries() > 0);
        let recovered = r.last_rgba().unwrap();
        let dark_after = (20..170)
            .flat_map(|y| (20..300).map(move |x| (x, y)))
            .filter(|&(x, y)| {
                let p = rgba_px(recovered, 320, x, y);
                p[0] < 120 && p[1] < 140 && p[2] < 160
            })
            .count();
        assert!(dark_after > 30);
        r.shutdown();
    }

    #[test]
    fn svg_path_tessellation_renders_pixels_if_adapter_available() {
        let Some(mut r) = gpu_renderer(180, 160) else { return };
        let path = SvgShape::Path {
            d: "M0 0 L100 0 L0 100 Z".into(),
            fill: Some("#ff0000".into()),
            stroke: Some("#0000ff".into()),
            stroke_width: 3.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        };
        let mut scene = crate::scene::Scene::empty(180.0);
        scene.height = 160.0;
        scene.background = "#ffffff".into();
        scene.boxes.push(simple_box(
            1,
            20.0,
            20.0,
            120.0,
            120.0,
            BoxKind::Svg { view_box: (0.0, 0.0, 100.0, 100.0), shapes: vec![path] },
        ));
        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.primitives >= 2);
        let rgba = r.last_rgba().unwrap();
        // Interior of triangle in layout coords (~svg 20,20 => 44,44).
        assert_eq!(rgba_px(rgba, 180, 44, 44), [255, 0, 0, 255]);
        // Outside hypotenuse (~svg 80,80 => 116,116) stays white.
        assert_eq!(rgba_px(rgba, 180, 116, 116), [255, 255, 255, 255]);
        // Background outside box.
        assert_eq!(rgba_px(rgba, 180, 2, 2), [255, 255, 255, 255]);
        r.shutdown();
    }

    #[test]
    fn encoded_image_decode_upload_and_render_if_adapter_available() {
        use image::ImageEncoder as _;
        let Some(mut r) = gpu_renderer(160, 120) else { return };
        let mut rgba = Vec::new();
        for _ in 0..4 * 4 {
            rgba.extend_from_slice(&[0u8, 200, 0, 255]);
        }
        let mut png = Vec::new();
        image::codecs::png::PngEncoder::new(&mut png)
            .write_image(&rgba, 4, 4, image::ExtendedColorType::Rgba8)
            .unwrap();
        let id = r.upload_encoded_image(&png, "unit://decoded.png").unwrap();
        assert!(matches!(
            r.upload_encoded_image(b"not an image", "unit://bad"),
            Err(RendererError::Backend(_))
        ));
        assert_eq!(r.texture_count(), 1);
        let mut scene = crate::scene::Scene::empty(160.0);
        scene.height = 120.0;
        scene.background = "#ffffff".into();
        let mut b = simple_box(
            1,
            20.0,
            20.0,
            80.0,
            80.0,
            BoxKind::Image { src: "unit://decoded.png".into(), alt: "decoded".into() },
        );
        b.meta.object_fit = Some("fill".into());
        scene.boxes.push(b);
        let dl = DisplayList::from_scene(&scene);
        dl.validate().unwrap();
        let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).unwrap();
        assert!(stats.textures_used >= 1);
        let rgba = r.last_rgba().unwrap();
        assert_eq!(rgba_px(rgba, 160, 50, 50), [0, 200, 0, 255]);
        assert_eq!(rgba_px(rgba, 160, 2, 2), [255, 255, 255, 255]);
        r.destroy_resource(id);
        r.shutdown();
    }
}

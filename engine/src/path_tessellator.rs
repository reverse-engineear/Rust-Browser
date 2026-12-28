//! Phase 2 SVG path parser and tessellation pipeline for the wgpu renderer.
//!
//! Converts SVG path data / basic `SvgShape` primitives into triangle meshes
//! using `lyon` (fill/stroke tessellation, flattening, curves, arcs). Colored
//! material/style is kept separate from geometry so the renderer can batch
//! triangles into its own vertex buffer.

#![cfg(feature = "wgpu")]

use lyon::math::{point, vector, Angle};
use lyon::path::builder::SvgPathBuilder;
use lyon::path::{ArcFlags, Path, Winding};
use lyon::tessellation::geometry_builder::BuffersBuilder;
use lyon::tessellation::{
    FillOptions, FillRule, FillTessellator, FillVertex, LineCap, LineJoin, StrokeOptions,
    StrokeTessellator, StrokeVertex, VertexBuffers,
};

use crate::scene::SvgShape;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Vertex2d {
    pub x: f32,
    pub y: f32,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Mesh {
    pub vertices: Vec<Vertex2d>,
    pub indices: Vec<u32>,
    /// `[min_x, min_y, max_x, max_y]` or `None` for empty mesh.
    pub bounds: Option<[f32; 4]>,
}

impl Mesh {
    pub fn is_empty(&self) -> bool {
        self.indices.is_empty()
    }

    pub fn triangles(&self) -> usize {
        self.indices.len() / 3
    }

    pub fn triangle(&self, i: usize) -> Option<[Vertex2d; 3]> {
        let base = i * 3;
        let a = *self.indices.get(base)? as usize;
        let b = *self.indices.get(base + 1)? as usize;
        let c = *self.indices.get(base + 2)? as usize;
        Some([
            *self.vertices.get(a)?,
            *self.vertices.get(b)?,
            *self.vertices.get(c)?,
        ])
    }

    pub fn bounds(&self) -> Option<[f32; 4]> {
        self.bounds
    }

    pub fn transform(&self, matrix: [f32; 6]) -> Mesh {
        let mut out = self.clone();
        for v in &mut out.vertices {
            let (x, y) = apply_matrix(matrix, v.x, v.y);
            v.x = x;
            v.y = y;
        }
        out.bounds = compute_bounds(&out.vertices);
        out
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum PathError {
    EmptyPath,
    MalformedPath(String),
    MalformedTransform(String),
    UnsupportedCommand(String),
    NonFinite(String),
    TooLarge { vertices: usize, indices: usize },
    Tessellation(String),
}

impl std::fmt::Display for PathError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PathError::EmptyPath => write!(f, "empty SVG path"),
            PathError::MalformedPath(s) => write!(f, "malformed SVG path: {s}"),
            PathError::MalformedTransform(s) => write!(f, "malformed SVG transform: {s}"),
            PathError::UnsupportedCommand(s) => write!(f, "unsupported SVG command: {s}"),
            PathError::NonFinite(s) => write!(f, "non-finite geometry: {s}"),
            PathError::TooLarge { vertices, indices } => {
                write!(f, "tessellation too large: {vertices} vertices, {indices} indices")
            }
            PathError::Tessellation(s) => write!(f, "tessellation failed: {s}"),
        }
    }
}

impl std::error::Error for PathError {}

#[derive(Debug, Clone)]
pub struct MeshCaps {
    pub max_vertices: usize,
    pub max_indices: usize,
    pub tolerance: f32,
    pub fill_rule: FillRule,
}

impl Default for MeshCaps {
    fn default() -> Self {
        MeshCaps {
            max_vertices: 1_000_000,
            max_indices: 1_000_000,
            tolerance: 0.1,
            fill_rule: FillRule::NonZero,
        }
    }
}

#[derive(Debug, Clone)]
pub struct StrokeStyle {
    pub width: f32,
    pub start_cap: LineCap,
    pub end_cap: LineCap,
    pub join: LineJoin,
    pub miter_limit: f32,
}

impl Default for StrokeStyle {
    fn default() -> Self {
        StrokeStyle {
            width: 1.0,
            start_cap: LineCap::Butt,
            end_cap: LineCap::Butt,
            join: LineJoin::Miter,
            miter_limit: 4.0,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct ShapeMesh {
    pub fill: Mesh,
    pub stroke: Mesh,
    pub fill_color: Option<String>,
    pub stroke_color: Option<String>,
}

fn apply_matrix(m: [f32; 6], x: f32, y: f32) -> (f32, f32) {
    (
        m[0] * x + m[2] * y + m[4],
        m[1] * x + m[3] * y + m[5],
    )
}

fn mul_matrix(a: [f32; 6], b: [f32; 6]) -> [f32; 6] {
    [
        a[0] * b[0] + a[2] * b[1],
        a[1] * b[0] + a[3] * b[1],
        a[0] * b[2] + a[2] * b[3],
        a[1] * b[2] + a[3] * b[3],
        a[0] * b[4] + a[2] * b[5] + a[4],
        a[1] * b[4] + a[3] * b[5] + a[5],
    ]
}

fn compute_bounds(vertices: &[Vertex2d]) -> Option<[f32; 4]> {
    let mut min_x = f32::INFINITY;
    let mut min_y = f32::INFINITY;
    let mut max_x = f32::NEG_INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for v in vertices {
        if !v.x.is_finite() || !v.y.is_finite() {
            return None;
        }
        min_x = min_x.min(v.x);
        min_y = min_y.min(v.y);
        max_x = max_x.max(v.x);
        max_y = max_y.max(v.y);
    }
    if min_x.is_finite() {
        Some([min_x, min_y, max_x, max_y])
    } else {
        None
    }
}

/// Parse a numeric token starting at `*idx`; advances past it.
fn parse_number(bytes: &[u8], idx: &mut usize) -> Result<f32, PathError> {
    let len = bytes.len();
    let mut i = *idx;
    while i < len && (bytes[i].is_ascii_whitespace() || bytes[i] == b',') {
        i += 1;
    }
    let start = i;
    if i < len && (bytes[i] == b'+' || bytes[i] == b'-') {
        i += 1;
    }
    let mut had_digit = false;
    while i < len && bytes[i].is_ascii_digit() {
        i += 1;
        had_digit = true;
    }
    if i < len && bytes[i] == b'.' {
        i += 1;
        while i < len && bytes[i].is_ascii_digit() {
            i += 1;
            had_digit = true;
        }
    }
    if !had_digit {
        return Err(PathError::MalformedPath(format!(
            "expected number at byte {}",
            start
        )));
    }
    if i < len && (bytes[i] == b'e' || bytes[i] == b'E') {
        let exp_start = i;
        i += 1;
        if i < len && (bytes[i] == b'+' || bytes[i] == b'-') {
            i += 1;
        }
        let mut exp_digits = false;
        while i < len && bytes[i].is_ascii_digit() {
            i += 1;
            exp_digits = true;
        }
        if !exp_digits {
            return Err(PathError::MalformedPath(format!(
                "invalid exponent at byte {exp_start}"
            )));
        }
    }
    let text = std::str::from_utf8(&bytes[start..i])
        .map_err(|_| PathError::MalformedPath("invalid UTF-8 number".into()))?;
    let value: f32 = text
        .parse()
        .map_err(|_| PathError::MalformedPath(format!("bad number `{text}`")))?;
    if !value.is_finite() {
        return Err(PathError::NonFinite(format!("number `{text}`")));
    }
    *idx = i;
    Ok(value)
}

/// Arc flags can be compact (`A 10 10 0 01 20 30`) so parse a single 0/1 char.
fn parse_flag(bytes: &[u8], idx: &mut usize) -> Result<bool, PathError> {
    let len = bytes.len();
    let mut i = *idx;
    while i < len && (bytes[i].is_ascii_whitespace() || bytes[i] == b',') {
        i += 1;
    }
    if i >= len {
        return Err(PathError::MalformedPath("missing arc flag".into()));
    }
    let flag = match bytes[i] {
        b'0' => false,
        b'1' => true,
        _ => {
            return Err(PathError::MalformedPath(format!(
                "arc flag must be 0/1 at byte {i}"
            )))
        }
    };
    *idx = i + 1;
    Ok(flag)
}

fn is_command_byte(b: u8) -> bool {
    matches!(
        b,
        b'M' | b'm'
            | b'L'
            | b'l'
            | b'H'
            | b'h'
            | b'V'
            | b'v'
            | b'C'
            | b'c'
            | b'S'
            | b's'
            | b'Q'
            | b'q'
            | b'T'
            | b't'
            | b'A'
            | b'a'
            | b'Z'
            | b'z'
    )
}

fn skip_separators(bytes: &[u8], idx: &mut usize) {
    while *idx < bytes.len()
        && (bytes[*idx].is_ascii_whitespace() || bytes[*idx] == b',')
    {
        *idx += 1;
    }
}

/// Parse SVG path data into a lyon `Path`.
pub fn parse_svg_path(d: &str) -> Result<Path, PathError> {
    if d.trim().is_empty() {
        return Err(PathError::EmptyPath);
    }
    if d.len() > 4 * 1024 * 1024 {
        return Err(PathError::MalformedPath("path data too large".into()));
    }
    let bytes = d.as_bytes();
    let mut idx = 0usize;
    let mut builder = Path::svg_builder();
    let mut cmd: Option<u8> = None;
    let mut current = (0.0f32, 0.0f32);
    let mut subpath_start = (0.0f32, 0.0f32);
    let mut last_ctrl = (0.0f32, 0.0f32);
    let mut last_cmd: Option<u8> = None;
    let mut any = false;
    let mut guard = 0usize;

    while {
        skip_separators(bytes, &mut idx);
        idx < bytes.len()
    } {
        guard += 1;
        if guard > 2_000_000 {
            return Err(PathError::MalformedPath("path command limit exceeded".into()));
        }
        let b = bytes[idx];
        if is_command_byte(b) {
            cmd = Some(b);
            idx += 1;
        } else if cmd.is_none() {
            return Err(PathError::MalformedPath(format!(
                "path must start with a command at byte {idx}"
            )));
        }
        let c = cmd.unwrap();
        let rel = c.is_ascii_lowercase();
        match c.to_ascii_uppercase() {
            b'M' => {
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (px, py) = if rel { (current.0 + x, current.1 + y) } else { (x, y) };
                builder.move_to(point(px, py));
                current = (px, py);
                subpath_start = current;
                any = true;
                // Subsequent coordinate pairs after M/m are implicit line-to.
                skip_separators(bytes, &mut idx);
                while idx < bytes.len() && !is_command_byte(bytes[idx]) {
                    let lx = parse_number(bytes, &mut idx)?;
                    let ly = parse_number(bytes, &mut idx)?;
                    let (nx, ny) = if rel {
                        (current.0 + lx, current.1 + ly)
                    } else {
                        (lx, ly)
                    };
                    builder.line_to(point(nx, ny));
                    current = (nx, ny);
                    skip_separators(bytes, &mut idx);
                }
                cmd = Some(if rel { b'l' } else { b'L' });
                last_ctrl = current;
                last_cmd = Some(c);
                continue;
            }
            b'L' => {
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (nx, ny) = if rel { (current.0 + x, current.1 + y) } else { (x, y) };
                builder.line_to(point(nx, ny));
                current = (nx, ny);
                any = true;
            }
            b'H' => {
                let x = parse_number(bytes, &mut idx)?;
                let nx = if rel { current.0 + x } else { x };
                builder.line_to(point(nx, current.1));
                current.0 = nx;
                any = true;
            }
            b'V' => {
                let y = parse_number(bytes, &mut idx)?;
                let ny = if rel { current.1 + y } else { y };
                builder.line_to(point(current.0, ny));
                current.1 = ny;
                any = true;
            }
            b'C' => {
                let x1 = parse_number(bytes, &mut idx)?;
                let y1 = parse_number(bytes, &mut idx)?;
                let x2 = parse_number(bytes, &mut idx)?;
                let y2 = parse_number(bytes, &mut idx)?;
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (c1x, c1y, c2x, c2y, nx, ny) = if rel {
                    (
                        current.0 + x1,
                        current.1 + y1,
                        current.0 + x2,
                        current.1 + y2,
                        current.0 + x,
                        current.1 + y,
                    )
                } else {
                    (x1, y1, x2, y2, x, y)
                };
                builder.cubic_bezier_to(
                    point(c1x, c1y),
                    point(c2x, c2y),
                    point(nx, ny),
                );
                last_ctrl = (c2x, c2y);
                current = (nx, ny);
                any = true;
            }
            b'S' => {
                let x2 = parse_number(bytes, &mut idx)?;
                let y2 = parse_number(bytes, &mut idx)?;
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (c2x, c2y, nx, ny) = if rel {
                    (current.0 + x2, current.1 + y2, current.0 + x, current.1 + y)
                } else {
                    (x2, y2, x, y)
                };
                let c1 = if matches!(last_cmd, Some(b'C') | Some(b'c') | Some(b'S') | Some(b's'))
                {
                    (
                        2.0 * current.0 - last_ctrl.0,
                        2.0 * current.1 - last_ctrl.1,
                    )
                } else {
                    current
                };
                builder.cubic_bezier_to(point(c1.0, c1.1), point(c2x, c2y), point(nx, ny));
                last_ctrl = (c2x, c2y);
                current = (nx, ny);
                any = true;
            }
            b'Q' => {
                let x1 = parse_number(bytes, &mut idx)?;
                let y1 = parse_number(bytes, &mut idx)?;
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (c1x, c1y, nx, ny) = if rel {
                    (current.0 + x1, current.1 + y1, current.0 + x, current.1 + y)
                } else {
                    (x1, y1, x, y)
                };
                builder.quadratic_bezier_to(point(c1x, c1y), point(nx, ny));
                last_ctrl = (c1x, c1y);
                current = (nx, ny);
                any = true;
            }
            b'T' => {
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (nx, ny) = if rel { (current.0 + x, current.1 + y) } else { (x, y) };
                let c1 = if matches!(last_cmd, Some(b'Q') | Some(b'q') | Some(b'T') | Some(b't'))
                {
                    (
                        2.0 * current.0 - last_ctrl.0,
                        2.0 * current.1 - last_ctrl.1,
                    )
                } else {
                    current
                };
                builder.quadratic_bezier_to(point(c1.0, c1.1), point(nx, ny));
                last_ctrl = c1;
                current = (nx, ny);
                any = true;
            }
            b'A' => {
                let rx = parse_number(bytes, &mut idx)?.abs();
                let ry = parse_number(bytes, &mut idx)?.abs();
                let rot = parse_number(bytes, &mut idx)?;
                let large_arc = parse_flag(bytes, &mut idx)?;
                let sweep = parse_flag(bytes, &mut idx)?;
                let x = parse_number(bytes, &mut idx)?;
                let y = parse_number(bytes, &mut idx)?;
                let (nx, ny) = if rel { (current.0 + x, current.1 + y) } else { (x, y) };
                if rx > 0.0 && ry > 0.0 && (nx != current.0 || ny != current.1) {
                    builder.arc_to(
                        vector(rx, ry),
                        Angle::radians(rot.to_radians()),
                        ArcFlags { large_arc, sweep },
                        point(nx, ny),
                    );
                } else if nx != current.0 || ny != current.1 {
                    builder.line_to(point(nx, ny));
                }
                current = (nx, ny);
                any = true;
            }
            b'Z' => {
                builder.close();
                current = subpath_start;
                any = true;
                last_ctrl = current;
                last_cmd = Some(c);
                // Z takes no arguments; next token must be a command or end.
                skip_separators(bytes, &mut idx);
                cmd = None;
                continue;
            }
            other => {
                return Err(PathError::UnsupportedCommand(format!(
                    "{}",
                    other as char
                )))
            }
        }
        last_cmd = Some(c);
        skip_separators(bytes, &mut idx);
        // If next byte is a number, repeat the same command (implicit repeat).
        if idx < bytes.len() && !is_command_byte(bytes[idx]) {
            // Keep cmd; M special handled above.
            continue;
        }
        cmd = None;
    }
    if !any {
        return Err(PathError::EmptyPath);
    }
    Ok(builder.build())
}

/// Parse an SVG transform list (`translate`, `scale`, `rotate`, `matrix`,
/// `skewX`, `skewY`) into a 2D affine matrix `[a,b,c,d,e,f]`.
pub fn parse_svg_transform(input: &str) -> Result<[f32; 6], PathError> {
    let mut mat = [1.0f32, 0.0, 0.0, 1.0, 0.0, 0.0];
    let bytes = input.as_bytes();
    let mut idx = 0usize;
    let mut guard = 0usize;
    while {
        skip_separators(bytes, &mut idx);
        idx < bytes.len()
    } {
        guard += 1;
        if guard > 10_000 {
            return Err(PathError::MalformedTransform("too many transforms".into()));
        }
        let start = idx;
        while idx < bytes.len() && bytes[idx].is_ascii_alphabetic() {
            idx += 1;
        }
        let name = std::str::from_utf8(&bytes[start..idx])
            .map_err(|_| PathError::MalformedTransform("invalid name".into()))?
            .to_ascii_lowercase();
        skip_separators(bytes, &mut idx);
        if idx >= bytes.len() || bytes[idx] != b'(' {
            return Err(PathError::MalformedTransform(format!(
                "expected '(' after {name}"
            )));
        }
        idx += 1;
        let args_start = idx;
        while idx < bytes.len() && bytes[idx] != b')' {
            idx += 1;
        }
        if idx >= bytes.len() {
            return Err(PathError::MalformedTransform(format!(
                "unclosed {name}(...)"
            )));
        }
        let args_str = std::str::from_utf8(&bytes[args_start..idx])
            .map_err(|_| PathError::MalformedTransform("invalid args".into()))?;
        idx += 1;
        let mut args: Vec<f32> = Vec::new();
        let ab = args_str.as_bytes();
        let mut ai = 0usize;
        while {
            skip_separators(ab, &mut ai);
            ai < ab.len()
        } {
            if args.len() >= 16 {
                return Err(PathError::MalformedTransform("too many args".into()));
            }
            args.push(parse_number(ab, &mut ai)?);
        }
        let local = match name.as_str() {
            "matrix" if args.len() == 6 => [args[0], args[1], args[2], args[3], args[4], args[5]],
            "translate" if args.len() == 1 => [1.0, 0.0, 0.0, 1.0, args[0], 0.0],
            "translate" if args.len() == 2 => [1.0, 0.0, 0.0, 1.0, args[0], args[1]],
            "scale" if args.len() == 1 => [args[0], 0.0, 0.0, args[0], 0.0, 0.0],
            "scale" if args.len() == 2 => [args[0], 0.0, 0.0, args[1], 0.0, 0.0],
            "rotate" if args.len() == 1 => rotate_matrix(args[0], 0.0, 0.0),
            "rotate" if args.len() == 3 => rotate_matrix(args[0], args[1], args[2]),
            "skewx" if args.len() == 1 => {
                [1.0, 0.0, args[0].to_radians().tan(), 1.0, 0.0, 0.0]
            }
            "skewy" if args.len() == 1 => {
                [1.0, args[0].to_radians().tan(), 0.0, 1.0, 0.0, 0.0]
            }
            _ => {
                return Err(PathError::MalformedTransform(format!(
                    "invalid {name} arguments ({})",
                    args.len()
                )))
            }
        };
        mat = mul_matrix(mat, local);
    }
    if mat.iter().any(|v| !v.is_finite()) {
        return Err(PathError::NonFinite("transform matrix".into()));
    }
    Ok(mat)
}

fn rotate_matrix(deg: f32, cx: f32, cy: f32) -> [f32; 6] {
    let (s, c) = deg.to_radians().sin_cos();
    let m = [c, s, -s, c, 0.0, 0.0];
    let t1 = [1.0, 0.0, 0.0, 1.0, cx, cy];
    let t2 = [1.0, 0.0, 0.0, 1.0, -cx, -cy];
    mul_matrix(mul_matrix(t1, m), t2)
}

fn check_caps(mesh: &Mesh, caps: &MeshCaps) -> Result<(), PathError> {
    if mesh.vertices.len() > caps.max_vertices || mesh.indices.len() > caps.max_indices {
        return Err(PathError::TooLarge {
            vertices: mesh.vertices.len(),
            indices: mesh.indices.len(),
        });
    }
    if mesh
        .vertices
        .iter()
        .any(|v| !v.x.is_finite() || !v.y.is_finite())
    {
        return Err(PathError::NonFinite("mesh vertex".into()));
    }
    Ok(())
}

fn mesh_from_buffers(buffers: VertexBuffers<Vertex2d, u32>) -> Mesh {
    let bounds = compute_bounds(&buffers.vertices);
    Mesh {
        vertices: buffers.vertices,
        indices: buffers.indices,
        bounds,
    }
}

/// Fill a parsed SVG path into a triangle mesh.
pub fn fill_path(path: &Path, caps: &MeshCaps) -> Result<Mesh, PathError> {
    let tolerance = if caps.tolerance.is_finite() && caps.tolerance > 0.0 {
        caps.tolerance
    } else {
        0.1
    };
    let mut buffers: VertexBuffers<Vertex2d, u32> = VertexBuffers::new();
    let mut tessellator = FillTessellator::new();
    let options = FillOptions::tolerance(tolerance).with_fill_rule(caps.fill_rule);
    tessellator
        .tessellate_path(
            path,
            &options,
            &mut BuffersBuilder::new(&mut buffers, |v: FillVertex| Vertex2d {
                x: v.position().x,
                y: v.position().y,
            }),
        )
        .map_err(|e| PathError::Tessellation(format!("{e:?}")))?;
    let mesh = mesh_from_buffers(buffers);
    check_caps(&mesh, caps)?;
    Ok(mesh)
}

/// Stroke a parsed SVG path into a triangle mesh.
pub fn stroke_path(
    path: &Path,
    style: &StrokeStyle,
    caps: &MeshCaps,
) -> Result<Mesh, PathError> {
    if !style.width.is_finite() || style.width <= 0.0 {
        return Err(PathError::MalformedPath("stroke width must be > 0".into()));
    }
    let tolerance = if caps.tolerance.is_finite() && caps.tolerance > 0.0 {
        caps.tolerance
    } else {
        0.1
    };
    let miter = if style.miter_limit.is_finite() && style.miter_limit >= 1.0 {
        style.miter_limit
    } else {
        4.0
    };
    let mut buffers: VertexBuffers<Vertex2d, u32> = VertexBuffers::new();
    let mut tessellator = StrokeTessellator::new();
    let options = StrokeOptions::tolerance(tolerance)
        .with_line_width(style.width)
        .with_start_cap(style.start_cap)
        .with_end_cap(style.end_cap)
        .with_line_join(style.join)
        .with_miter_limit(miter);
    tessellator
        .tessellate_path(
            path,
            &options,
            &mut BuffersBuilder::new(&mut buffers, |v: StrokeVertex| Vertex2d {
                x: v.position().x,
                y: v.position().y,
            }),
        )
        .map_err(|e| PathError::Tessellation(format!("{e:?}")))?;
    let mesh = mesh_from_buffers(buffers);
    check_caps(&mesh, caps)?;
    Ok(mesh)
}

pub fn tessellate_path_data(
    d: &str,
    fill_rule: FillRule,
    stroke: Option<&StrokeStyle>,
    caps: &MeshCaps,
) -> Result<ShapeMesh, PathError> {
    let path = parse_svg_path(d)?;
    let mut caps2 = caps.clone();
    caps2.fill_rule = fill_rule;
    let fill = if fill_rule == FillRule::NonZero || fill_rule == FillRule::EvenOdd {
        // Both rules are valid; empty fill returns empty mesh, not an error.
        fill_path(&path, &caps2).unwrap_or_default()
    } else {
        Mesh::default()
    };
    let stroke_mesh = if let Some(st) = stroke {
        stroke_path(&path, st, caps)?
    } else {
        Mesh::default()
    };
    Ok(ShapeMesh {
        fill,
        stroke: stroke_mesh,
        fill_color: None,
        stroke_color: None,
    })
}

fn rect_path(x: f32, y: f32, w: f32, h: f32, rx: f32) -> Result<Path, PathError> {
    if w <= 0.0 || h <= 0.0 || !w.is_finite() || !h.is_finite() {
        return Err(PathError::MalformedPath("invalid rect".into()));
    }
    let mut builder = Path::svg_builder();
    let r = rx.max(0.0).min(w * 0.5).min(h * 0.5);
    if r <= 0.0 {
        builder.move_to(point(x, y));
        builder.line_to(point(x + w, y));
        builder.line_to(point(x + w, y + h));
        builder.line_to(point(x, y + h));
        builder.close();
    } else {
        let k = 0.552_284_75;
        let c = r * k;
        builder.move_to(point(x + r, y));
        builder.line_to(point(x + w - r, y));
        builder.cubic_bezier_to(
            point(x + w - r + c, y),
            point(x + w, y + r - c),
            point(x + w, y + r),
        );
        builder.line_to(point(x + w, y + h - r));
        builder.cubic_bezier_to(
            point(x + w, y + h - r + c),
            point(x + w - r + c, y + h),
            point(x + w - r, y + h),
        );
        builder.line_to(point(x + r, y + h));
        builder.cubic_bezier_to(
            point(x + r - c, y + h),
            point(x, y + h - r + c),
            point(x, y + h - r),
        );
        builder.line_to(point(x, y + r));
        builder.cubic_bezier_to(
            point(x, y + r - c),
            point(x + r - c, y),
            point(x + r, y),
        );
        builder.close();
    }
    Ok(builder.build())
}

fn circle_path(cx: f32, cy: f32, r: f32) -> Result<Path, PathError> {
    if r <= 0.0 || !r.is_finite() {
        return Err(PathError::MalformedPath("invalid circle radius".into()));
    }
    let k = 0.552_284_75 * r;
    let mut builder = Path::svg_builder();
    builder.move_to(point(cx + r, cy));
    builder.cubic_bezier_to(
        point(cx + r, cy + k),
        point(cx + k, cy + r),
        point(cx, cy + r),
    );
    builder.cubic_bezier_to(
        point(cx - k, cy + r),
        point(cx - r, cy + k),
        point(cx - r, cy),
    );
    builder.cubic_bezier_to(
        point(cx - r, cy - k),
        point(cx - k, cy - r),
        point(cx, cy - r),
    );
    builder.cubic_bezier_to(
        point(cx + k, cy - r),
        point(cx + r, cy - k),
        point(cx + r, cy),
    );
    builder.close();
    Ok(builder.build())
}

fn line_path(x1: f32, y1: f32, x2: f32, y2: f32) -> Path {
    let mut builder = Path::svg_builder();
    builder.move_to(point(x1, y1));
    builder.line_to(point(x2, y2));
    builder.build()
}

/// Tessellate a scene `SvgShape` (Path/Rect/Circle/Line) with optional fill
/// and stroke styles, returning separate fill/stroke meshes and colors.
pub fn tessellate_svg_shape(
    shape: &SvgShape,
    fill_rule: FillRule,
    stroke_style: Option<&StrokeStyle>,
    caps: &MeshCaps,
) -> Result<ShapeMesh, PathError> {
    let (path, fill_color, stroke_color, stroke_width, tf) = match shape {
        SvgShape::Path {
            d,
            fill,
            stroke,
            stroke_width,
            tf,
        } => {
            let path = parse_svg_path(d)?;
            (
                path,
                fill.clone(),
                stroke.clone(),
                *stroke_width,
                *tf,
            )
        }
        SvgShape::Rect {
            x,
            y,
            w,
            h,
            rx,
            fill,
            stroke,
            stroke_width,
            tf,
        } => (
            rect_path(*x, *y, *w, *h, *rx)?,
            fill.clone(),
            stroke.clone(),
            *stroke_width,
            *tf,
        ),
        SvgShape::Circle {
            cx,
            cy,
            r,
            fill,
            stroke,
            stroke_width,
            tf,
        } => (
            circle_path(*cx, *cy, *r)?,
            fill.clone(),
            stroke.clone(),
            *stroke_width,
            *tf,
        ),
        SvgShape::Line {
            x1,
            y1,
            x2,
            y2,
            stroke,
            stroke_width,
            tf,
        } => (
            line_path(*x1, *y1, *x2, *y2),
            None,
            stroke.clone(),
            *stroke_width,
            *tf,
        ),
    };
    if tf.iter().any(|v| !v.is_finite()) {
        return Err(PathError::NonFinite("shape transform".into()));
    }
    let is_identity = (tf[0] - 1.0).abs() < 1e-6
        && tf[1].abs() < 1e-6
        && tf[2].abs() < 1e-6
        && (tf[3] - 1.0).abs() < 1e-6
        && tf[4].abs() < 1e-6
        && tf[5].abs() < 1e-6;
    let mut local_caps = caps.clone();
    local_caps.fill_rule = fill_rule;
    // For Line, only stroke should be generated.
    let fill = if fill_color.is_some() {
        fill_path(&path, &local_caps)?
    } else {
        Mesh::default()
    };
    let mut stroke_mesh = Mesh::default();
    if (stroke_style.is_some() || stroke_color.is_some())
        && (stroke_style.is_some() || stroke_width > 0.0)
    {
        let mut st = stroke_style.cloned().unwrap_or_default();
        st.width = if st.width > 0.0 && stroke_style.is_some() {
            st.width
        } else {
            stroke_width
        };
        stroke_mesh = stroke_path(&path, &st, caps)?;
    }
    let (fill, stroke) = if is_identity {
        (fill, stroke_mesh)
    } else {
        (
            fill.transform(tf),
            stroke_mesh.transform(tf),
        )
    };
    check_caps(&fill, caps)?;
    check_caps(&stroke, caps)?;
    Ok(ShapeMesh {
        fill,
        stroke,
        fill_color,
        stroke_color,
    })
}

/// Convenience polygon fill used by tests/basic primitives.
pub fn tessellate_polygon(points: &[(f32, f32)], rule: FillRule, caps: &MeshCaps) -> Result<Mesh, PathError> {
    if points.len() < 3 {
        return Ok(Mesh::default());
    }
    let mut builder = Path::svg_builder();
    builder.move_to(point(points[0].0, points[0].1));
    for (x, y) in &points[1..] {
        if !x.is_finite() || !y.is_finite() {
            return Err(PathError::NonFinite("polygon point".into()));
        }
        builder.line_to(point(*x, *y));
    }
    builder.close();
    let path = builder.build();
    let mut c = caps.clone();
    c.fill_rule = rule;
    fill_path(&path, &c)
}

/// Useful winding helper for fill tessellation callers.
pub fn winding_for(rule: FillRule) -> Winding {
    match rule {
        FillRule::NonZero => Winding::Positive,
        FillRule::EvenOdd => Winding::Positive,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tri_area(mesh: &Mesh) -> f64 {
        let mut area = 0.0f64;
        for i in 0..mesh.triangles() {
            let Some([a, b, c]) = mesh.triangle(i) else { continue };
            let ax = a.x as f64;
            let ay = a.y as f64;
            let bx = b.x as f64;
            let by = b.y as f64;
            let cx = c.x as f64;
            let cy = c.y as f64;
            area += ((bx - ax) * (cy - ay) - (cx - ax) * (by - ay)).abs() * 0.5;
        }
        area
    }

    #[test]
    fn parses_absolute_relative_hv_curves_and_multiple_subpaths() {
        let p = parse_svg_path("M 0 0 L 10 0 l 0 10 H 0 V 0 Z M 20 20 h 5 v 5 z").unwrap();
        assert!(p.iter().count() >= 5);
        let caps = MeshCaps::default();
        let fill = fill_path(&p, &caps).unwrap();
        assert!(!fill.is_empty());
        assert!(fill.bounds.is_some());
    }

    #[test]
    fn parses_smooth_curves_and_arcs() {
        let p = parse_svg_path("M0 0 C 10 0 20 10 20 20 S 30 40 40 20 Q 50 0 60 20 T 80 20").unwrap();
        assert!(p.iter().count() >= 6);
        let arc = parse_svg_path("M 0 0 A 10 10 0 0 1 20 0 Z").unwrap();
        let caps = MeshCaps::default();
        let mesh = fill_path(&arc, &caps).unwrap();
        assert!(!mesh.is_empty());
    }

    #[test]
    fn compact_arc_flags_and_exponents_parse() {
        let p = parse_svg_path("M0,0 A5,5 0 01 10,0 Z").unwrap();
        assert!(p.iter().count() >= 3);
        let e = parse_svg_path("M1e1 1e1 L 2e1 1e1 L 2e1 2e1 Z").unwrap();
        assert!(e.iter().count() >= 3);
    }

    #[test]
    fn malformed_paths_return_errors_without_panicking() {
        for bad in ["", "L 10 10", "M 10", "M 0 0 L 1 2 3", "M0 0 Q 1 2", "M0 0 A 10 10 0 2 0 1 1", "M0 0 X 1 2", "M0 0 L 1 2e"] {
            let r = std::panic::catch_unwind(|| parse_svg_path(bad));
            assert!(r.is_ok(), "panicked on {bad:?}");
        }
        assert!(parse_svg_path("").is_err());
        assert!(parse_svg_path("M 0 0 L 1 2e").is_err());
    }

    #[test]
    fn fill_rule_nonzero_vs_evenodd_hole_area_differs() {
        // Outer 10x10 square + inner 4x4 square with same direction: nonzero
        // fills the hole, evenodd leaves a hole.
        let d = "M0 0 H10 V10 H0 Z M3 3 H7 V7 H3 Z";
        let path = parse_svg_path(d).unwrap();
        let mut nz = MeshCaps::default();
        nz.fill_rule = FillRule::NonZero;
        let mut eo = MeshCaps::default();
        eo.fill_rule = FillRule::EvenOdd;
        let m_nz = fill_path(&path, &nz).unwrap();
        let m_eo = fill_path(&path, &eo).unwrap();
        let a_nz = tri_area(&m_nz);
        let a_eo = tri_area(&m_eo);
        assert!((a_nz - 100.0).abs() < 0.5, "nz area {a_nz}");
        assert!((a_eo - 84.0).abs() < 0.5, "eo area {a_eo}");
    }

    #[test]
    fn stroke_generates_triangles_with_bounds() {
        let path = parse_svg_path("M0 0 L 20 0 L 20 20").unwrap();
        let style = StrokeStyle {
            width: 2.0,
            start_cap: LineCap::Round,
            end_cap: LineCap::Round,
            join: LineJoin::Miter,
            miter_limit: 4.0,
        };
        let mesh = stroke_path(&path, &style, &MeshCaps::default()).unwrap();
        assert!(!mesh.is_empty());
        let b = mesh.bounds.unwrap();
        assert!(b[0] <= -0.5 && b[2] >= 20.5, "bounds={b:?}");
        // Butt/round caps still produce finite triangles.
        assert!(tri_area(&mesh) > 0.0);
    }

    #[test]
    fn transforms_parse_and_compose() {
        let m = parse_svg_transform("translate(10,20) scale(2) rotate(90)").unwrap();
        let (x, y) = apply_matrix(m, 1.0, 0.0);
        assert!(x.is_finite() && y.is_finite());
        let t = parse_svg_transform("rotate(90 10 10)").unwrap();
        let (x, y) = apply_matrix(t, 20.0, 10.0);
        assert!((x - 10.0).abs() < 1e-4 && (y - 20.0).abs() < 1e-4, "{x},{y}");
        for bad in ["translate(1", "matrix(1 2 3)", "scale(1) foo(2)"] {
            assert!(parse_svg_transform(bad).is_err(), "bad={bad}");
        }
    }

    #[test]
    fn svg_shape_rect_circle_line_path_and_transform() {
        let caps = MeshCaps::default();
        let rect = SvgShape::Rect {
            x: 0.0,
            y: 0.0,
            w: 20.0,
            h: 10.0,
            rx: 2.0,
            fill: Some("#ff0000".into()),
            stroke: Some("#000".into()),
            stroke_width: 1.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        };
        let out = tessellate_svg_shape(&rect, FillRule::NonZero, None, &caps).unwrap();
        assert!(!out.fill.is_empty());
        assert!(!out.stroke.is_empty());
        assert_eq!(out.fill_color.as_deref(), Some("#ff0000"));
        assert!((tri_area(&out.fill) - 196.6).abs() < 2.0, "rounded rect area {}", tri_area(&out.fill));
        let circle = SvgShape::Circle {
            cx: 5.0,
            cy: 5.0,
            r: 5.0,
            fill: Some("#00f".into()),
            stroke: None,
            stroke_width: 1.0,
            tf: [2.0, 0.0, 0.0, 2.0, 0.0, 0.0],
        };
        let cm = tessellate_svg_shape(&circle, FillRule::NonZero, None, &caps).unwrap();
        assert!((tri_area(&cm.fill) - 314.0).abs() < 10.0, "circle area {}", tri_area(&cm.fill));
        assert!(cm.stroke.is_empty());
        let line = SvgShape::Line {
            x1: 0.0,
            y1: 0.0,
            x2: 10.0,
            y2: 0.0,
            stroke: Some("#111".into()),
            stroke_width: 2.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        };
        let lm = tessellate_svg_shape(&line, FillRule::NonZero, None, &caps).unwrap();
        assert!(lm.fill.is_empty());
        assert!(!lm.stroke.is_empty());
        let path = SvgShape::Path {
            d: "M0 0 L 10 0 L 0 10 Z".into(),
            fill: Some("#fff".into()),
            stroke: None,
            stroke_width: 1.0,
            tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        };
        let pm = tessellate_svg_shape(&path, FillRule::NonZero, None, &caps).unwrap();
        assert!((tri_area(&pm.fill) - 50.0).abs() < 0.5);
    }

    #[test]
    fn caps_and_empty_paths_are_bounded() {
        let caps = MeshCaps { max_vertices: 2, max_indices: 1, ..Default::default() };
        let path = parse_svg_path("M0 0 L 10 0 L 10 10 Z").unwrap();
        let r = fill_path(&path, &caps);
        assert!(matches!(r, Err(PathError::TooLarge { .. })));
        let empty = tessellate_polygon(&[(0.0, 0.0), (1.0, 1.0)], FillRule::NonZero, &MeshCaps::default()).unwrap();
        assert!(empty.is_empty());
        let huge = MeshCaps { max_vertices: 1_000_000, max_indices: 1_000_000, ..Default::default() };
        let ok = parse_svg_path("M0 0 L 1 1").unwrap();
        let mesh = fill_path(&ok, &huge).unwrap();
        assert!(mesh.is_empty()); // open segment has no fill area
    }
}

//! Minimal Rust `wgpu` offscreen prototype renderer (Phase 1/2 gate).
//!
//! Scope of this prototype: real adapter/device detection, a WGSL colored-quad
//! pipeline, offscreen RGBA8 render target, GPU→CPU readback, resize, device
//! loss simulation/recovery, resize/cleanup and frame timing/statistics.
//! Text shaping/glyphs, image textures, rounded corners, gradients, filters and
//! platform surface presentation are intentionally NOT claimed yet; those are
//! Phase 2/3 work documented in `docs/RENDERER_MIGRATION_PLAN.md`.

#![cfg(feature = "wgpu")]

use crate::display_list::{DisplayList, PaintCommand};
use crate::scene::BoxKind;
use crate::renderer::{
    FrameInfo, PresentStats, RenderStats, Renderer, RendererCapabilities,
    RendererConfig, RendererError, RendererInfo, RendererKind, RendererStatus, ResourceId,
    TextureDesc,
};
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::mpsc;
use std::time::Instant;

const TARGET_FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8Unorm;

const SHADER_WGSL: &str = r#"
struct VertexInput {
    @location(0) pos: vec2<f32>,
    @location(1) color: vec4<f32>,
};
struct VertexOutput {
    @builtin(position) pos: vec4<f32>,
    @location(0) color: vec4<f32>,
};
@vertex
fn vs_main(in: VertexInput) -> VertexOutput {
    var out: VertexOutput;
    out.pos = vec4<f32>(in.pos, 0.0, 1.0);
    out.color = in.color;
    return out;
}
@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    return in.color;
}
"#;

struct GpuState {
    device: wgpu::Device,
    queue: wgpu::Queue,
    pipeline: wgpu::RenderPipeline,
    target: wgpu::Texture,
    target_view: wgpu::TextureView,
    readback: wgpu::Buffer,
    bytes_per_row: u32,
    width: u32,
    height: u32,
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
    textures: HashMap<ResourceId, TextureDesc>,
    next_resource_id: u64,
    frame_index: u64,
    last_stats: Option<RenderStats>,
    last_rgba: Option<Vec<u8>>,
    last_size: Option<(u32, u32)>,
    recoveries: u32,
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
            supports_images: false,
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

fn create_target(
    device: &wgpu::Device,
    width: u32,
    height: u32,
) -> Result<(wgpu::Texture, wgpu::TextureView, wgpu::Buffer, u32), RendererError> {
    let bytes_per_row = (width * 4).div_ceil(wgpu::COPY_BYTES_PER_ROW_ALIGNMENT) * wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("rust_browser_wgpu_target"),
        size: wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: TARGET_FORMAT,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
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

fn create_pipeline(device: &wgpu::Device) -> wgpu::RenderPipeline {
    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("rust_browser_wgpu_quad_shader"),
        source: wgpu::ShaderSource::Wgsl(Cow::Borrowed(SHADER_WGSL)),
    });
    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("rust_browser_wgpu_quad_pipeline"),
        layout: None,
        vertex: wgpu::VertexState {
            module: &shader,
            entry_point: Some("vs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            buffers: &[wgpu::VertexBufferLayout {
                array_stride: 6 * 4,
                step_mode: wgpu::VertexStepMode::Vertex,
                attributes: &[
                    wgpu::VertexAttribute {
                        format: wgpu::VertexFormat::Float32x2,
                        offset: 0,
                        shader_location: 0,
                    },
                    wgpu::VertexAttribute {
                        format: wgpu::VertexFormat::Float32x4,
                        offset: 2 * 4,
                        shader_location: 1,
                    },
                ],
            }],
        },
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        fragment: Some(wgpu::FragmentState {
            module: &shader,
            entry_point: Some("fs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            targets: &[Some(wgpu::ColorTargetState {
                format: TARGET_FORMAT,
                blend: Some(wgpu::BlendState::ALPHA_BLENDING),
                write_mask: wgpu::ColorWrites::ALL,
            })],
        }),
        multiview: None,
        cache: None,
    })
}

fn parse_hex_digit(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Small CSS color parser used only by the prototype boxes. Unknown values
/// return None (caller skips paint, never guesses).
pub fn parse_css_color(raw: &str) -> Option<[f32; 4]> {
    let s = raw.trim().to_ascii_lowercase();
    if s.is_empty() {
        return None;
    }
    if s.starts_with('#') {
        let hex = &s[1..];
        let h = |i: usize| -> Option<u8> { parse_hex_digit(hex.as_bytes()[i]) };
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
        "transparent" => Some([0.0, 0.0, 0.0, 0.0]),
        _ => None,
    }
}

fn box_fill_color(b: &crate::scene::SceneBox) -> Option<[f32; 4]> {
    match &b.kind {
        BoxKind::Block { bg, gradient, border, .. } => bg
            .as_deref()
            .and_then(parse_css_color)
            .or_else(|| gradient.as_ref().and_then(|(a, _)| parse_css_color(a)))
            .or_else(|| border.as_ref().and_then(|(c, _)| parse_css_color(c))),
        BoxKind::Text { bg, .. } => bg.as_deref().and_then(parse_css_color),
        BoxKind::Input { bg, .. } => bg.as_deref().and_then(parse_css_color),
        BoxKind::Button { bg, .. } => bg.as_deref().and_then(parse_css_color),
        _ => None,
    }
}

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

fn apply_mat(m: [f32; 6], x: f32, y: f32) -> (f32, f32) {
    (m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5])
}

fn to_ndc(x: f32, y: f32, w: f32, h: f32) -> [f32; 2] {
    [x / w * 2.0 - 1.0, 1.0 - y / h * 2.0]
}

#[derive(Clone, Copy)]
enum LayerKind {
    Clip,
    Transform,
}

fn build_vertices(list: &DisplayList, width: f32, height: f32) -> (Vec<f32>, usize) {
    let mut verts: Vec<f32> = Vec::new();
    let mut max_clip: Option<[f32; 4]> = None; // x0,y0,x1,y1
    let mut clip_stack: Vec<Option<[f32; 4]>> = Vec::new();
    let mut tf = [1.0f32, 0.0, 0.0, 1.0, 0.0, 0.0];
    let mut tf_stack: Vec<[f32; 6]> = Vec::new();
    let mut layers: Vec<LayerKind> = Vec::new();
    let mut boxes_drawn = 0usize;

    for cmd in &list.commands {
        match cmd {
            PaintCommand::ClipRect { rect, .. } => {
                let mut r = [rect[0], rect[1], rect[0] + rect[2], rect[1] + rect[3]];
                if let Some(cur) = max_clip {
                    r[0] = r[0].max(cur[0]);
                    r[1] = r[1].max(cur[1]);
                    r[2] = r[2].min(cur[2]);
                    r[3] = r[3].min(cur[3]);
                }
                max_clip = Some(r);
                clip_stack.push(Some(r));
                layers.push(LayerKind::Clip);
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
                tf_stack.push(tf);
                tf = mat_mul(tf, local);
                layers.push(LayerKind::Transform);
            }
            PaintCommand::PopLayer { .. } => {
                if let Some(kind) = layers.pop() {
                    match kind {
                        LayerKind::Clip => {
                            clip_stack.pop();
                            max_clip = clip_stack.last().copied().flatten();
                        }
                        LayerKind::Transform => {
                            if let Some(prev) = tf_stack.pop() {
                                tf = prev;
                            }
                        }
                    }
                }
            }
            PaintCommand::DrawBox(b) => {
                let Some(mut color) = box_fill_color(b) else { continue };
                if b.w <= 0.0 || b.h <= 0.0 {
                    continue;
                }
                let opacity = if b.opacity.is_finite() {
                    b.opacity.clamp(0.0, 1.0)
                } else {
                    1.0
                };
                color[3] *= opacity;
                if color[3] <= 0.0 {
                    continue;
                }
                let mut x0 = b.x;
                let mut y0 = b.y;
                let mut x1 = b.x + b.w;
                let mut y1 = b.y + b.h;
                if let Some(c) = max_clip {
                    // Clip in layout coordinates before transforming; this
                    // prototype approximates rotated clips with an AABB.
                    x0 = x0.max(c[0]);
                    y0 = y0.max(c[1]);
                    x1 = x1.min(c[2]);
                    y1 = y1.min(c[3]);
                    if x1 <= x0 || y1 <= y0 {
                        continue;
                    }
                }
                let (ax, ay) = apply_mat(tf, x0, y0);
                let (bx, by) = apply_mat(tf, x1, y0);
                let (cx, cy) = apply_mat(tf, x1, y1);
                let (dx, dy) = apply_mat(tf, x0, y1);
                let p = [
                    to_ndc(ax, ay, width, height),
                    to_ndc(bx, by, width, height),
                    to_ndc(cx, cy, width, height),
                    to_ndc(dx, dy, width, height),
                ];
                let mut push_vertex = |pt: [f32; 2]| {
                    verts.extend_from_slice(&[pt[0], pt[1], color[0], color[1], color[2], color[3]]);
                };
                // Two triangles (clockwise/counter-clockwise does not matter
                // because culling is disabled by default).
                push_vertex(p[0]);
                push_vertex(p[1]);
                push_vertex(p[2]);
                push_vertex(p[0]);
                push_vertex(p[2]);
                push_vertex(p[3]);
                boxes_drawn += 1;
            }
        }
    }
    (verts, boxes_drawn)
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
            next_resource_id: 1,
            frame_index: 0,
            last_stats: None,
            last_rgba: None,
            last_size: None,
            recoveries: 0,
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

    /// Test hook to exercise device-loss state/recovery without crashing the
    /// process. Real devices set `DeviceLost` when poll/map fails.
    pub fn simulate_device_lost_for_test(&mut self) {
        self.status = RendererStatus::DeviceLost;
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
                supports_text: false,
                supports_images: false,
                supports_canvas: false,
                supports_device_recovery: true,
                supports_platform_texture: false,
                max_texture_dimension: self.max_texture_dimension,
            },
        }
    }

    fn initialize_gpu(&mut self, config: RendererConfig) -> Result<RendererInfo, RendererError> {
        if config.width == 0
            || config.height == 0
            || config.width > 16384
            || config.height > 16384
            || !config.scale_factor.is_finite()
            || config.scale_factor <= 0.0
            || config.scale_factor > 16.0
        {
            return Err(RendererError::InvalidConfig(format!(
                "width={} height={} scale={}",
                config.width, config.height, config.scale_factor
            )));
        }
        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor::default());
        let adapters = choose_adapters(&instance, config.prefer_software_adapter);
        let adapter = adapters.into_iter().next().ok_or_else(|| {
            RendererError::Unsupported(
                "no wgpu adapter (Vulkan/DX12/Metal/GL unavailable)".into(),
            )
        })?;
        let ai = adapter.get_info();
        let limits = adapter.limits();
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
            label: Some("rust_browser_wgpu_device"),
            required_features: wgpu::Features::empty(),
            required_limits: wgpu::Limits::downlevel_defaults(),
            ..Default::default()
        }))
        .map_err(|e| RendererError::Backend(format!("request_device failed: {e}")))?;
        let pipeline = create_pipeline(&device);
        let (target, target_view, readback, bytes_per_row) =
            create_target(&device, config.width, config.height)?;
        self.config = config.clone();
        self.adapter_name = ai.name.clone();
        self.backend_name = format!("wgpu_{:?}", ai.backend).to_lowercase();
        self.device_type = format!("{:?}", ai.device_type).to_lowercase();
        self.driver = format!("{} {}", ai.driver, ai.driver_info);
        self.max_texture_dimension = limits.max_texture_dimension_2d;
        self.gpu = Some(GpuState {
            device,
            queue,
            pipeline,
            target,
            target_view,
            readback,
            bytes_per_row,
            width: config.width,
            height: config.height,
        });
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
        Ok(())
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
        if width == 0
            || height == 0
            || width > 16384
            || height > 16384
            || !scale_factor.is_finite()
            || scale_factor <= 0.0
            || scale_factor > 16.0
        {
            return Err(RendererError::InvalidDimensions(format!(
                "width={width} height={height} scale={scale_factor}"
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
        list.validate()
            .map_err(RendererError::InvalidDisplayList)?;
        let Some(gpu) = self.gpu.as_ref() else {
            return Err(RendererError::NotInitialized);
        };
        let prep_start = Instant::now();
        let bg = parse_css_color(&list.background).unwrap_or([1.0, 1.0, 1.0, 1.0]);
        let (vertices, boxes_drawn) = build_vertices(list, gpu.width as f32, gpu.height as f32);
        let vertex_bytes: Vec<u8> = vertices
            .iter()
            .flat_map(|v| v.to_le_bytes())
            .collect();
        let cpu_prepare_us = prep_start.elapsed().as_micros() as u64;

        let gpu = self.gpu.as_mut().unwrap();
        let render_start = Instant::now();
        let vertex_buffer = if !vertex_bytes.is_empty() {
            let buf = gpu.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("rust_browser_wgpu_vertices"),
                size: vertex_bytes.len() as u64,
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            gpu.queue.write_buffer(&buf, 0, &vertex_bytes);
            Some(buf)
        } else {
            None
        };

        let mut encoder = gpu
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("rust_browser_wgpu_encoder"),
            });
        {
            let mut rp = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("rust_browser_wgpu_pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &gpu.target_view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color {
                            r: bg[0] as f64 * bg[3] as f64,
                            g: bg[1] as f64 * bg[3] as f64,
                            b: bg[2] as f64 * bg[3] as f64,
                            a: bg[3] as f64,
                        }),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            if let Some(vb) = &vertex_buffer {
                rp.set_pipeline(&gpu.pipeline);
                rp.set_vertex_buffer(0, vb.slice(..));
                rp.draw(0..(vertices.len() / 6) as u32, 0..1);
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
            self.status = RendererStatus::DeviceLost;
            return Err(RendererError::DeviceLost(format!("device poll failed: {e}")));
        }
        match rx.recv() {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                self.status = RendererStatus::DeviceLost;
                return Err(RendererError::DeviceLost(format!("map_async failed: {e}")));
            }
            Err(_) => {
                self.status = RendererStatus::DeviceLost;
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

        self.frame_index = frame.frame_index.max(self.frame_index + 1);
        let stats = RenderStats {
            backend: self.backend_name.clone(),
            commands: list.commands.len(),
            boxes: list.stats.boxes,
            draw_calls: if vertex_buffer.is_some() { 1 } else { 0 },
            primitives: boxes_drawn,
            vertices: (vertices.len() / 6) as u64,
            textures_used: 0,
            cpu_prepare_us,
            render_us,
            readback_us,
            readback_bytes: rgba.len(),
        };
        self.last_size = Some((gpu.width, gpu.height));
        self.last_rgba = Some(rgba);
        self.last_stats = Some(stats.clone());
        Ok(stats)
    }

    fn present(&mut self) -> Result<PresentStats, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        Ok(PresentStats {
            frame_index: self.frame_index,
            presented: true,
            present_us: 0,
            note: "offscreen wgpu prototype: RGBA frame ready in readback buffer (no platform surface yet)".into(),
        })
    }

    fn create_texture(&mut self, desc: TextureDesc) -> Result<ResourceId, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        if desc.width == 0 || desc.height == 0 || desc.width > 16384 || desc.height > 16384 {
            return Err(RendererError::InvalidDimensions(format!(
                "texture {}x{}",
                desc.width, desc.height
            )));
        }
        let id = ResourceId(self.next_resource_id);
        self.next_resource_id += 1;
        self.textures.insert(id, desc);
        Ok(id)
    }

    fn update_texture(&mut self, id: ResourceId, data: &[u8]) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let desc = self
            .textures
            .get(&id)
            .ok_or_else(|| RendererError::MissingResource(format!("texture {:?}", id)))?;
        let expected = desc.width as usize * desc.height as usize * 4;
        if data.len() != expected {
            return Err(RendererError::InvalidDimensions(format!(
                "texture data {} bytes, expected {}",
                data.len(),
                expected
            )));
        }
        // Full texture upload pipeline arrives with image support in Phase 2;
        // do not claim image rendering while only tracking metadata.
        Ok(())
    }

    fn destroy_resource(&mut self, id: ResourceId) {
        self.textures.remove(&id);
    }

    fn recover_device(&mut self) -> Result<(), RendererError> {
        if !self.initialized && self.gpu.is_none() {
            return Err(RendererError::NotInitialized);
        }
        let config = self.config.clone();
        self.gpu = None;
        self.initialized = false;
        self.textures.clear();
        self.last_rgba = None;
        self.last_stats = None;
        self.initialize_gpu(config)?;
        self.recoveries = self.recoveries.saturating_add(1);
        Ok(())
    }

    fn poll_status(&mut self) -> RendererStatus {
        if self.status == RendererStatus::Ready {
            let poll_error = match &self.gpu {
                // Non-blocking device check; a real lost device can surface
                // here or on submission/map, transitioning to DeviceLost.
                Some(gpu) => gpu.device.poll(wgpu::PollType::Poll).err().map(|e| format!("device poll: {e}")),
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

}

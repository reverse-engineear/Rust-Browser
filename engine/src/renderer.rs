//! Renderer lifecycle abstraction shared by the Flutter capture backend and
//! the optional Rust `wgpu` backend.
//!
//! Phase 1 introduces this abstraction without changing the production default:
//! the Flutter shell keeps painting with `CustomPainter`; `FlutterSceneBackend`
//! is the lifecycle/adapter model for that renderer and validates the same
//! typed [`DisplayList`] that a future wgpu backend consumes. The `wgpu`
//! backend is feature-gated and must pass its offscreen prototype gates before
//! becoming selectable as a default.

use crate::display_list::{DisplayList, DISPLAY_LIST_VERSION};
use std::collections::HashMap;
use std::time::Instant;

/// Feature-independent renderer kind. String names are accepted by FFI/runtime
/// selection and are documented in `docs/RENDERER_MIGRATION_PLAN.md`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RendererKind {
    /// Existing Flutter `CustomPainter` path; pixels are produced in Flutter.
    FlutterScene,
    /// Native Rust wgpu renderer (offscreen prototype first, then surface).
    Wgpu,
}

impl RendererKind {
    pub fn as_str(self) -> &'static str {
        match self {
            RendererKind::FlutterScene => "flutter",
            RendererKind::Wgpu => "wgpu",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "flutter" | "flutterscene" | "flutter-scene" | "custompaint" | "custompainter" => {
                Some(RendererKind::FlutterScene)
            }
            "wgpu" | "wgpu-offscreen" | "wgpu-offscreen-rgba" => Some(RendererKind::Wgpu),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct RendererConfig {
    pub width: u32,
    pub height: u32,
    pub scale_factor: f32,
    pub prefer_software_adapter: bool,
    pub app_name: String,
}

impl Default for RendererConfig {
    fn default() -> Self {
        RendererConfig {
            width: 800,
            height: 600,
            scale_factor: 1.0,
            prefer_software_adapter: false,
            app_name: "rust_browser".into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct RendererCapabilities {
    pub gpu_rendering: bool,
    pub offscreen_readback: bool,
    pub scene_json_compatible: bool,
    pub supports_text: bool,
    pub supports_images: bool,
    pub supports_canvas: bool,
    pub supports_device_recovery: bool,
    pub supports_platform_texture: bool,
    pub max_texture_dimension: u32,
}

impl RendererCapabilities {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"gpuRendering\":{},\"offscreenReadback\":{},\"sceneJsonCompatible\":{},\"supportsText\":{},\"supportsImages\":{},\"supportsCanvas\":{},\"supportsDeviceRecovery\":{},\"supportsPlatformTexture\":{},\"maxTextureDimension\":{}}}",
            self.gpu_rendering,
            self.offscreen_readback,
            self.scene_json_compatible,
            self.supports_text,
            self.supports_images,
            self.supports_canvas,
            self.supports_device_recovery,
            self.supports_platform_texture,
            self.max_texture_dimension,
        )
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct RendererInfo {
    pub kind: RendererKind,
    pub backend: String,
    pub adapter_name: String,
    pub device_type: String,
    pub initialized: bool,
    pub fallback_reason: Option<String>,
    pub capabilities: RendererCapabilities,
}

impl RendererInfo {
    pub fn to_json(&self) -> String {
        let fallback = match &self.fallback_reason {
            Some(r) => format!("\"{}\"", crate::json::escape(r)),
            None => "null".into(),
        };
        format!(
            "{{\"kind\":\"{}\",\"backend\":\"{}\",\"adapterName\":\"{}\",\"deviceType\":\"{}\",\"initialized\":{},\"fallbackReason\":{},\"capabilities\":{}}}",
            self.kind.as_str(),
            crate::json::escape(&self.backend),
            crate::json::escape(&self.adapter_name),
            crate::json::escape(&self.device_type),
            self.initialized,
            fallback,
            self.capabilities.to_json(),
        )
    }
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct FrameInfo {
    pub frame_index: u64,
    pub time_ms: f64,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct RenderStats {
    pub backend: String,
    pub commands: usize,
    pub boxes: usize,
    pub draw_calls: usize,
    pub primitives: usize,
    pub vertices: u64,
    pub textures_used: usize,
    pub cpu_prepare_us: u64,
    pub render_us: u64,
    pub readback_us: u64,
    pub readback_bytes: usize,
}

impl RenderStats {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"backend\":\"{}\",\"commands\":{},\"boxes\":{},\"drawCalls\":{},\"primitives\":{},\"vertices\":{},\"texturesUsed\":{},\"cpuPrepareUs\":{},\"renderUs\":{},\"readbackUs\":{},\"readbackBytes\":{}}}",
            crate::json::escape(&self.backend),
            self.commands,
            self.boxes,
            self.draw_calls,
            self.primitives,
            self.vertices,
            self.textures_used,
            self.cpu_prepare_us,
            self.render_us,
            self.readback_us,
            self.readback_bytes,
        )
    }
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct PresentStats {
    pub frame_index: u64,
    pub presented: bool,
    pub present_us: u64,
    pub note: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum RendererStatus {
    Uninitialized,
    Ready,
    DeviceLost,
    ShuttingDown,
    Failed(String),
}

impl RendererStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            RendererStatus::Uninitialized => "uninitialized",
            RendererStatus::Ready => "ready",
            RendererStatus::DeviceLost => "device_lost",
            RendererStatus::ShuttingDown => "shutting_down",
            RendererStatus::Failed(_) => "failed",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum RendererError {
    AlreadyInitialized,
    NotInitialized,
    InvalidConfig(String),
    InvalidDisplayList(String),
    InvalidDimensions(String),
    MissingResource(String),
    Unsupported(String),
    DeviceLost(String),
    Backend(String),
}

impl std::fmt::Display for RendererError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RendererError::AlreadyInitialized => write!(f, "renderer already initialized"),
            RendererError::NotInitialized => write!(f, "renderer not initialized"),
            RendererError::InvalidConfig(s) => write!(f, "invalid renderer config: {s}"),
            RendererError::InvalidDisplayList(s) => write!(f, "invalid display list: {s}"),
            RendererError::InvalidDimensions(s) => write!(f, "invalid dimensions: {s}"),
            RendererError::MissingResource(s) => write!(f, "missing renderer resource: {s}"),
            RendererError::Unsupported(s) => write!(f, "unsupported: {s}"),
            RendererError::DeviceLost(s) => write!(f, "device lost: {s}"),
            RendererError::Backend(s) => write!(f, "backend error: {s}"),
        }
    }
}

impl std::error::Error for RendererError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TextureDesc {
    pub width: u32,
    pub height: u32,
    pub label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ResourceId(pub u64);

struct TextureRecord {
    desc: TextureDesc,
    bytes: usize,
    updates: u64,
}

/// Renderer lifecycle contract. Both Flutter and wgpu implementations consume
/// the same typed [`DisplayList`]; no HTML/CSS/layout logic lives here.
pub trait Renderer {
    fn backend_kind(&self) -> RendererKind;
    fn initialize(&mut self, config: RendererConfig) -> Result<RendererInfo, RendererError>;
    fn resize(&mut self, width: u32, height: u32, scale_factor: f32) -> Result<(), RendererError>;
    fn render(
        &mut self,
        list: &DisplayList,
        frame: FrameInfo,
    ) -> Result<RenderStats, RendererError>;
    fn present(&mut self) -> Result<PresentStats, RendererError>;
    fn create_texture(&mut self, desc: TextureDesc) -> Result<ResourceId, RendererError>;
    fn update_texture(&mut self, id: ResourceId, data: &[u8]) -> Result<(), RendererError>;
    fn destroy_resource(&mut self, id: ResourceId);
    fn recover_device(&mut self) -> Result<(), RendererError>;
    fn poll_status(&mut self) -> RendererStatus;
    fn info(&self) -> RendererInfo;
    fn shutdown(&mut self);
}

/// Adapter/lifecycle implementation for the existing Flutter
/// `CustomPainter` renderer. Painting/presentation remain in Dart/Flutter; this
/// type owns the shared validation, resource accounting and status state so
/// the shell and future wgpu backend have an identical lifecycle contract.
pub struct FlutterSceneBackend {
    config: RendererConfig,
    initialized: bool,
    status: RendererStatus,
    info: RendererInfo,
    textures: HashMap<ResourceId, TextureRecord>,
    next_resource_id: u64,
    frame_index: u64,
    last_stats: Option<RenderStats>,
}

impl FlutterSceneBackend {
    pub fn new() -> Self {
        FlutterSceneBackend {
            config: RendererConfig::default(),
            initialized: false,
            status: RendererStatus::Uninitialized,
            info: RendererInfo {
                kind: RendererKind::FlutterScene,
                backend: "flutter_custompainter".into(),
                adapter_name: "Flutter/Skia Impeller rasterizer".into(),
                device_type: "flutter_engine".into(),
                initialized: false,
                fallback_reason: None,
                capabilities: RendererCapabilities {
                    gpu_rendering: false,
                    offscreen_readback: false,
                    scene_json_compatible: true,
                    supports_text: true,
                    supports_images: true,
                    supports_canvas: true,
                    supports_device_recovery: true,
                    supports_platform_texture: true,
                    max_texture_dimension: 0,
                },
            },
            textures: HashMap::new(),
            next_resource_id: 1,
            frame_index: 0,
            last_stats: None,
        }
    }

    pub fn config(&self) -> &RendererConfig {
        &self.config
    }

    pub fn last_stats(&self) -> Option<&RenderStats> {
        self.last_stats.as_ref()
    }
}

impl Default for FlutterSceneBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl Renderer for FlutterSceneBackend {
    fn backend_kind(&self) -> RendererKind {
        RendererKind::FlutterScene
    }

    fn initialize(&mut self, config: RendererConfig) -> Result<RendererInfo, RendererError> {
        if self.initialized {
            return Err(RendererError::AlreadyInitialized);
        }
        if config.width == 0
            || config.height == 0
            || config.width > 65536
            || config.height > 65536
            || !config.scale_factor.is_finite()
            || config.scale_factor <= 0.0
            || config.scale_factor > 16.0
        {
            return Err(RendererError::InvalidConfig(format!(
                "width={} height={} scale={}",
                config.width, config.height, config.scale_factor
            )));
        }
        self.config = config;
        self.initialized = true;
        self.status = RendererStatus::Ready;
        self.info.initialized = true;
        Ok(self.info.clone())
    }

    fn resize(&mut self, width: u32, height: u32, scale_factor: f32) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        if width == 0
            || height == 0
            || width > 65536
            || height > 65536
            || !scale_factor.is_finite()
            || scale_factor <= 0.0
            || scale_factor > 16.0
        {
            return Err(RendererError::InvalidDimensions(format!(
                "width={width} height={height} scale={scale_factor}"
            )));
        }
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
            return Err(RendererError::DeviceLost("Flutter engine rasterizer".into()));
        }
        list.validate()
            .map_err(RendererError::InvalidDisplayList)?;
        if list.version != DISPLAY_LIST_VERSION {
            return Err(RendererError::InvalidDisplayList("version mismatch".into()));
        }
        let start = Instant::now();
        let mut draw_calls = 0usize;
        let mut primitives = 0usize;
        for cmd in &list.commands {
            match cmd {
                crate::display_list::PaintCommand::DrawBox(_) => {
                    draw_calls += 1;
                    primitives += 1;
                }
                _ => {}
            }
        }
        self.frame_index = frame.frame_index.max(self.frame_index + 1);
        let stats = RenderStats {
            backend: "flutter_custompainter".into(),
            commands: list.stats.commands,
            boxes: list.stats.boxes,
            draw_calls,
            primitives,
            vertices: 0,
            textures_used: list.stats.resources,
            cpu_prepare_us: start.elapsed().as_micros() as u64,
            render_us: 0,
            readback_us: 0,
            readback_bytes: 0,
        };
        self.last_stats = Some(stats.clone());
        Ok(stats)
    }

    fn present(&mut self) -> Result<PresentStats, RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let start = Instant::now();
        Ok(PresentStats {
            frame_index: self.frame_index,
            presented: true,
            present_us: start.elapsed().as_micros() as u64,
            note: "Flutter compositor presents the CustomPainter scene".into(),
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
        self.textures.insert(
            id,
            TextureRecord {
                desc,
                bytes: 0,
                updates: 0,
            },
        );
        Ok(id)
    }

    fn update_texture(&mut self, id: ResourceId, data: &[u8]) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        let rec = self
            .textures
            .get_mut(&id)
            .ok_or_else(|| RendererError::MissingResource(format!("texture {:?}", id)))?;
        rec.bytes = data.len();
        rec.updates += 1;
        let _ = &rec.desc;
        Ok(())
    }

    fn destroy_resource(&mut self, id: ResourceId) {
        self.textures.remove(&id);
    }

    fn recover_device(&mut self) -> Result<(), RendererError> {
        if !self.initialized {
            return Err(RendererError::NotInitialized);
        }
        // Flutter owns its GPU device/recovery; this adapter returns to Ready
        // and drops cached texture bookkeeping.
        self.textures.clear();
        self.status = RendererStatus::Ready;
        Ok(())
    }

    fn poll_status(&mut self) -> RendererStatus {
        self.status.clone()
    }

    fn info(&self) -> RendererInfo {
        self.info.clone()
    }

    fn shutdown(&mut self) {
        self.textures.clear();
        self.last_stats = None;
        self.initialized = false;
        self.status = RendererStatus::ShuttingDown;
        self.info.initialized = false;
    }
}

/// Returns honest capability/availability information for the requested kind.
/// When the `wgpu` feature is unavailable, the fallback reason is explicit and
/// callers must not pretend GPU rendering happened.
pub fn requested_renderer_info(kind: RendererKind) -> RendererInfo {
    match kind {
        RendererKind::FlutterScene => FlutterSceneBackend::new().info(),
        RendererKind::Wgpu => {
            #[cfg(feature = "wgpu")]
            {
                crate::renderer_wgpu::probe_info()
            }
            #[cfg(not(feature = "wgpu"))]
            {
                RendererInfo {
                    kind: RendererKind::Wgpu,
                    backend: "wgpu".into(),
                    adapter_name: String::new(),
                    device_type: "unavailable".into(),
                    initialized: false,
                    fallback_reason: Some(
                        "crate feature `wgpu` is not enabled in this build".into(),
                    ),
                    capabilities: RendererCapabilities::default(),
                }
            }
        }
    }
}

/// Selects a renderer, falling back to the Flutter scene backend with an
/// explicit `fallback_reason` when the requested backend is unavailable or
/// fails to initialize.
pub fn create_renderer_with_fallback(
    requested: RendererKind,
    config: RendererConfig,
) -> (Box<dyn Renderer>, RendererInfo, Option<String>) {
    let info = requested_renderer_info(requested);
    let _ = &info;
    if requested == RendererKind::Wgpu {
        #[cfg(feature = "wgpu")]
        {
            match crate::renderer_wgpu::WgpuRenderer::new() {
                Ok(mut r) => match r.initialize(config.clone()) {
                    Ok(init_info) => {
                        return (Box::new(r), init_info, None);
                    }
                    Err(e) => {
                        let reason = format!("wgpu initialize failed: {e}");
                        let mut flutter = FlutterSceneBackend::new();
                        let mut fallback_info = flutter.info();
                        fallback_info.fallback_reason = Some(reason.clone());
                        let _ = flutter.initialize(config);
                        return (Box::new(flutter), fallback_info, Some(reason));
                    }
                },
                Err(e) => {
                    let reason = format!("wgpu unavailable: {e}");
                    let mut flutter = FlutterSceneBackend::new();
                    let mut fallback_info = flutter.info();
                    fallback_info.fallback_reason = Some(reason.clone());
                    let _ = flutter.initialize(config);
                    return (Box::new(flutter), fallback_info, Some(reason));
                }
            }
        }
        #[cfg(not(feature = "wgpu"))]
        {
            let reason = info
                .fallback_reason
                .clone()
                .unwrap_or_else(|| "wgpu backend unavailable".into());
            let mut flutter = FlutterSceneBackend::new();
            let mut fallback_info = flutter.info();
            fallback_info.fallback_reason = Some(reason.clone());
            let _ = flutter.initialize(config);
            return (Box::new(flutter), fallback_info, Some(reason));
        }
    }
    let mut flutter = FlutterSceneBackend::new();
    match flutter.initialize(config) {
        Ok(mut init_info) => {
            init_info.fallback_reason = None;
            (Box::new(flutter), init_info, None)
        }
        Err(e) => {
            let reason = format!("Flutter renderer config rejected: {e}");
            let mut fallback_info = flutter.info();
            fallback_info.fallback_reason = Some(reason.clone());
            (Box::new(flutter), fallback_info, Some(reason))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::display_list::DisplayList;
    use crate::html::Document;
    use crate::layout::layout_with_css_sized;

    fn scene_list() -> DisplayList {
        let doc = Document::parse(
            "<html><body><div style=\"width:80px;height:40px;background:#123456\">A</div></body></html>",
        );
        let scene = layout_with_css_sized(&doc, 390.0, 844.0, "");
        DisplayList::from_scene(&scene)
    }

    #[test]
    fn flutter_backend_lifecycle_resize_render_present_and_cleanup() {
        let mut r = FlutterSceneBackend::new();
        assert_eq!(r.poll_status(), RendererStatus::Uninitialized);
        assert!(r.render(&scene_list(), FrameInfo::default()).is_err());
        let info = r.initialize(RendererConfig::default()).unwrap();
        assert!(info.initialized);
        assert_eq!(r.poll_status(), RendererStatus::Ready);
        assert!(r.initialize(RendererConfig::default()).is_err());

        r.resize(1024, 768, 2.0).unwrap();
        assert_eq!(r.config().width, 1024);
        assert!(r.resize(0, 100, 1.0).is_err());

        let dl = scene_list();
        dl.validate().unwrap();
        let stats = r
            .render(&dl, FrameInfo { frame_index: 7, time_ms: 1.0 })
            .unwrap();
        assert_eq!(stats.boxes, dl.stats.boxes);
        assert_eq!(stats.backend, "flutter_custompainter");
        let present = r.present().unwrap();
        assert!(present.presented);
        assert_eq!(present.frame_index, 7);

        let tid = r
            .create_texture(TextureDesc {
                width: 16,
                height: 16,
                label: "t".into(),
            })
            .unwrap();
        r.update_texture(tid, &[0u8; 16 * 16 * 4]).unwrap();
        assert!(r.update_texture(ResourceId(9999), &[]).is_err());
        r.destroy_resource(tid);
        assert!(r.update_texture(tid, &[]).is_err());

        r.recover_device().unwrap();
        assert_eq!(r.poll_status(), RendererStatus::Ready);
        r.shutdown();
        assert_eq!(r.poll_status(), RendererStatus::ShuttingDown);
        assert!(r.render(&dl, FrameInfo::default()).is_err());
    }

    #[test]
    fn invalid_display_list_rejected_by_renderer() {
        let mut r = FlutterSceneBackend::new();
        r.initialize(RendererConfig::default()).unwrap();
        let mut dl = scene_list();
        dl.width = f32::NAN;
        assert!(matches!(
            r.render(&dl, FrameInfo::default()),
            Err(RendererError::InvalidDisplayList(_))
        ));
    }

    #[test]
    fn fallback_selection_reports_honest_reason_when_wgpu_missing() {
        let (renderer, info, fallback) =
            create_renderer_with_fallback(RendererKind::Wgpu, RendererConfig::default());
        if !cfg!(feature = "wgpu") {
            assert_eq!(renderer.backend_kind(), RendererKind::FlutterScene);
            assert!(fallback.is_some());
            assert!(info.fallback_reason.is_some());
        }
        assert!(!info.backend.is_empty());
    }

    #[test]
    fn kind_parsing_and_info_json_are_stable() {
        assert_eq!(RendererKind::parse("flutter"), Some(RendererKind::FlutterScene));
        assert_eq!(RendererKind::parse("wgpu-offscreen"), Some(RendererKind::Wgpu));
        assert_eq!(RendererKind::parse("unknown"), None);
        let info = requested_renderer_info(RendererKind::FlutterScene);
        let json = info.to_json();
        assert!(json.contains("\"kind\":\"flutter\""));
        assert!(json.contains("\"gpuRendering\":false"));
        assert!(json.contains("\"sceneJsonCompatible\":true"));
    }
}

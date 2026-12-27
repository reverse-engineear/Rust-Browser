//! Platform GPU surface / presentation abstraction for the Flutter shell + native
//! GPU renderer.
//!
//! The abstraction is intentionally independent of `wgpu`: the Flutter/Linux side
//! owns platform texture embedding, while the Rust engine can either hand back
//! bounded offscreen RGBA readback frames or target a platform-owned native
//! texture (identified by `texture_id`). Capability reporting is truthful: when a
//! platform cannot prove zero-copy texture embedding, the registry selects the
//! offscreen readback path and records why.
//!
//! The Dart counterpart lives in `app/lib/platform/gpu_surface.dart` and speaks
//! protocol v1 on the `rust_browser/gpu_surface` MethodChannel.

use std::collections::HashMap;
use std::fmt;

/// Maximum accepted surface dimension when the caller does not provide one.
pub const DEFAULT_MAX_DIMENSION: u32 = 8192;
/// Bytes per pixel for the supported `rgba8888` readback format.
pub const RGBA_BYTES_PER_PIXEL: usize = 4;

/// Description of a surface requested by the presentation layer.
#[derive(Debug, Clone, PartialEq)]
pub struct GpuSurfaceDescriptor {
    pub width: u32,
    pub height: u32,
    pub scale_factor: f32,
    pub label: String,
}

impl GpuSurfaceDescriptor {
    pub fn new(
        width: u32,
        height: u32,
        scale_factor: f32,
        label: impl Into<String>,
    ) -> Self {
        Self {
            width,
            height,
            scale_factor,
            label: label.into(),
        }
    }

    /// Validate dimensions, scale factor and label against a hard limit.
    pub fn validate(&self, max_dimension: u32) -> Result<(), GpuSurfaceError> {
        let limit = max_dimension.max(1);
        if self.width == 0 || self.height == 0 {
            return Err(GpuSurfaceError::InvalidDescriptor(format!(
                "surface '{}' must have non-zero dimensions (got {}x{})",
                self.label, self.width, self.height
            )));
        }
        if self.width > limit || self.height > limit {
            return Err(GpuSurfaceError::InvalidDescriptor(format!(
                "surface '{}' is {}x{}, exceeding max dimension {limit}",
                self.label, self.width, self.height
            )));
        }
        if !self.scale_factor.is_finite() || self.scale_factor <= 0.0 {
            return Err(GpuSurfaceError::InvalidDescriptor(format!(
                "surface '{}' has invalid scale factor {}",
                self.label, self.scale_factor
            )));
        }
        if self.label.trim().is_empty() {
            return Err(GpuSurfaceError::InvalidDescriptor(
                "surface label must not be empty".to_string(),
            ));
        }
        Ok(())
    }

    /// Expected byte length of an `rgba8888` frame for these dimensions.
    pub fn expected_rgba_len(&self) -> Option<usize> {
        let pixels = usize::try_from(self.width)
            .ok()?
            .checked_mul(usize::try_from(self.height).ok()?)?;
        pixels.checked_mul(RGBA_BYTES_PER_PIXEL)
    }
}

/// Presentation path selected for a surface.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum GpuSurfaceKind {
    /// Engine renders offscreen and hands RGBA bytes to the shell.
    OffscreenReadback,
    /// Engine renders into a platform-owned texture identified by `texture_id`.
    NativeTexture,
}

impl GpuSurfaceKind {
    /// Wire name shared with the Dart / Linux MethodChannel protocol.
    pub fn as_str(&self) -> &'static str {
        match self {
            GpuSurfaceKind::OffscreenReadback => "offscreenReadback",
            GpuSurfaceKind::NativeTexture => "nativeTexture",
        }
    }
}

impl fmt::Display for GpuSurfaceKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Honest capability report for a surface implementation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GpuSurfaceCapabilities {
    pub available: bool,
    pub texture_embedding: bool,
    pub zero_copy: bool,
    pub platform: String,
    pub backend: String,
    pub reason: Option<String>,
    pub max_dimension: u32,
}

impl GpuSurfaceCapabilities {
    /// Portable offscreen readback capability (no texture embedding, no zero-copy).
    pub fn offscreen_readback(platform: impl Into<String>, max_dimension: u32) -> Self {
        Self {
            available: true,
            texture_embedding: false,
            zero_copy: false,
            platform: platform.into(),
            backend: "offscreen-readback".to_string(),
            reason: None,
            max_dimension: max_dimension.max(1),
        }
    }

    /// Unavailable capability with an explicit reason.
    pub fn unavailable(
        platform: impl Into<String>,
        backend: impl Into<String>,
        reason: impl Into<String>,
    ) -> Self {
        Self {
            available: false,
            texture_embedding: false,
            zero_copy: false,
            platform: platform.into(),
            backend: backend.into(),
            reason: Some(reason.into()),
            max_dimension: 0,
        }
    }

    /// Enforce internal consistency so callers never receive an over-claim:
    /// zero-copy requires texture embedding, and unavailable capabilities carry a
    /// reason. Returns the sanitized value.
    pub fn sanitized(mut self) -> Self {
        if !self.texture_embedding {
            self.zero_copy = false;
        }
        if self.max_dimension == 0 && self.available {
            self.available = false;
            self.reason = Some("max dimension is 0".to_string());
        }
        if !self.available {
            if self.reason.as_deref().map(str::trim).unwrap_or("").is_empty() {
                self.reason = Some("surface is unavailable".to_string());
            }
            self.zero_copy = false;
            self.texture_embedding = false;
        } else if self.reason.as_deref().map(str::trim) == Some("") {
            self.reason = None;
        }
        self
    }

    pub fn with_platform(mut self, platform: impl Into<String>) -> Self {
        self.platform = platform.into();
        self
    }

    pub fn with_backend(mut self, backend: impl Into<String>) -> Self {
        self.backend = backend.into();
        self
    }
}

/// Errors returned by GPU surface implementations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GpuSurfaceError {
    Unavailable(String),
    InvalidDescriptor(String),
    InvalidFrame(String),
    NotInitialized,
    Shutdown,
    Unsupported(String),
    DeviceLost(String),
    PresentFailed(String),
    ResizeFailed(String),
}

impl fmt::Display for GpuSurfaceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            GpuSurfaceError::Unavailable(msg) => write!(f, "gpu surface unavailable: {msg}"),
            GpuSurfaceError::InvalidDescriptor(msg) => {
                write!(f, "invalid gpu surface descriptor: {msg}")
            }
            GpuSurfaceError::InvalidFrame(msg) => write!(f, "invalid gpu surface frame: {msg}"),
            GpuSurfaceError::NotInitialized => write!(f, "gpu surface is not initialized"),
            GpuSurfaceError::Shutdown => write!(f, "gpu surface has been shut down"),
            GpuSurfaceError::Unsupported(msg) => write!(f, "gpu surface unsupported: {msg}"),
            GpuSurfaceError::DeviceLost(msg) => write!(f, "gpu device lost: {msg}"),
            GpuSurfaceError::PresentFailed(msg) => write!(f, "gpu surface present failed: {msg}"),
            GpuSurfaceError::ResizeFailed(msg) => write!(f, "gpu surface resize failed: {msg}"),
        }
    }
}

impl std::error::Error for GpuSurfaceError {}

/// A presented frame handed from the renderer to the presentation layer.
///
/// `bytes` is the payload byte count. Readback frames carry `rgba`; native
/// texture frames carry `texture_id` and no CPU pixels.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GpuSurfaceFrame {
    pub seq: u64,
    pub width: u32,
    pub height: u32,
    pub rgba: Option<Vec<u8>>,
    pub texture_id: Option<u64>,
    pub bytes: usize,
}

impl GpuSurfaceFrame {
    pub fn is_readback(&self) -> bool {
        self.rgba.is_some()
    }

    pub fn is_native_texture(&self) -> bool {
        self.texture_id.is_some() && self.rgba.is_none()
    }
}

/// Shared trait implemented by GPU surface backends.
pub trait GpuSurfaceTrait {
    /// One-time configuration with the initial descriptor.
    fn initialize(&mut self, descriptor: GpuSurfaceDescriptor) -> Result<(), GpuSurfaceError>;
    /// Resize the surface and update the scale factor.
    fn resize(
        &mut self,
        width: u32,
        height: u32,
        scale_factor: f32,
    ) -> Result<(), GpuSurfaceError>;
    /// Submit an `rgba8888` frame for the current dimensions. Returns the frame
    /// with its assigned monotonic sequence number.
    fn present_frame(&mut self, rgba: &[u8]) -> Result<GpuSurfaceFrame, GpuSurfaceError>;
    /// Current honest capability report.
    fn capabilities(&self) -> GpuSurfaceCapabilities;
    /// Recover after a lost GPU device, preserving surface configuration.
    fn recover_device(&mut self) -> Result<(), GpuSurfaceError>;
    /// Release native/pixel resources. Idempotent.
    fn shutdown(&mut self) -> Result<(), GpuSurfaceError>;
    /// Which presentation path this implementation serves.
    fn kind(&self) -> GpuSurfaceKind {
        GpuSurfaceKind::OffscreenReadback
    }
}

/// Bounded offscreen readback surface with a single latest-frame handoff slot.
///
/// Frames are handed off through a one-deep pending slot: presenting a newer
/// frame while an older one is still pending replaces the older frame and
/// increments `dropped_frames`. The consumer acknowledges delivery by sequence
/// number with [`OffscreenGpuSurface::ack_frame`]; stale acknowledgements never
/// clear a newer pending frame. Sequence numbers are monotonic for the lifetime
/// of the surface (including across device recovery).
#[derive(Debug, Clone)]
pub struct OffscreenGpuSurface {
    max_dimension: u32,
    platform: String,
    descriptor: Option<GpuSurfaceDescriptor>,
    initialized: bool,
    shutdown: bool,
    next_seq: u64,
    pending: Option<GpuSurfaceFrame>,
    last_acked_seq: u64,
    dropped_frames: u64,
    presented_frames: u64,
    device_epoch: u32,
}

impl Default for OffscreenGpuSurface {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_DIMENSION)
    }
}

impl OffscreenGpuSurface {
    pub fn new(max_dimension: u32) -> Self {
        Self::with_platform(max_dimension, "portable")
    }

    pub fn with_platform(max_dimension: u32, platform: impl Into<String>) -> Self {
        Self {
            max_dimension: max_dimension.max(1),
            platform: platform.into(),
            descriptor: None,
            initialized: false,
            shutdown: false,
            next_seq: 0,
            pending: None,
            last_acked_seq: 0,
            dropped_frames: 0,
            presented_frames: 0,
            device_epoch: 0,
        }
    }

    pub fn max_dimension(&self) -> u32 {
        self.max_dimension
    }

    pub fn descriptor(&self) -> Option<&GpuSurfaceDescriptor> {
        self.descriptor.as_ref()
    }

    pub fn pending_frame(&self) -> Option<&GpuSurfaceFrame> {
        self.pending.as_ref()
    }

    pub fn pending_seq(&self) -> Option<u64> {
        self.pending.as_ref().map(|f| f.seq)
    }

    pub fn acked_seq(&self) -> u64 {
        self.last_acked_seq
    }

    pub fn dropped_frames(&self) -> u64 {
        self.dropped_frames
    }

    pub fn presented_frames(&self) -> u64 {
        self.presented_frames
    }

    pub fn last_seq(&self) -> u64 {
        self.next_seq
    }

    pub fn device_epoch(&self) -> u32 {
        self.device_epoch
    }

    pub fn is_initialized(&self) -> bool {
        self.initialized && !self.shutdown
    }

    /// Acknowledge delivery of the pending frame. Returns `true` when `seq`
    /// matched the pending frame and cleared it; stale or mismatched
    /// acknowledgements return `false` without touching the pending slot.
    pub fn ack_frame(&mut self, seq: u64) -> Result<bool, GpuSurfaceError> {
        self.ensure_active()?;
        match self.pending.as_ref() {
            Some(frame) if frame.seq == seq => {
                self.pending = None;
                self.last_acked_seq = seq;
                Ok(true)
            }
            _ => Ok(false),
        }
    }

    fn ensure_active(&self) -> Result<(), GpuSurfaceError> {
        if self.shutdown {
            return Err(GpuSurfaceError::Shutdown);
        }
        if !self.initialized || self.descriptor.is_none() {
            return Err(GpuSurfaceError::NotInitialized);
        }
        Ok(())
    }

    fn validate_dims(&self, width: u32, height: u32, scale_factor: f32) -> Result<(), GpuSurfaceError> {
        let label = self
            .descriptor
            .as_ref()
            .map(|d| d.label.clone())
            .unwrap_or_else(|| "offscreen".to_string());
        GpuSurfaceDescriptor::new(width, height, scale_factor, label).validate(self.max_dimension)
    }
}

impl GpuSurfaceTrait for OffscreenGpuSurface {
    fn initialize(&mut self, descriptor: GpuSurfaceDescriptor) -> Result<(), GpuSurfaceError> {
        if self.shutdown {
            return Err(GpuSurfaceError::Shutdown);
        }
        descriptor.validate(self.max_dimension)?;
        if let Some(expected) = descriptor.expected_rgba_len() {
            if expected == 0 {
                return Err(GpuSurfaceError::InvalidDescriptor(
                    "surface frame size overflows".to_string(),
                ));
            }
        } else {
            return Err(GpuSurfaceError::InvalidDescriptor(
                "surface frame size overflows".to_string(),
            ));
        }
        self.descriptor = Some(descriptor);
        self.initialized = true;
        self.next_seq = 0;
        self.pending = None;
        self.last_acked_seq = 0;
        self.dropped_frames = 0;
        self.presented_frames = 0;
        self.device_epoch = 0;
        Ok(())
    }

    fn resize(
        &mut self,
        width: u32,
        height: u32,
        scale_factor: f32,
    ) -> Result<(), GpuSurfaceError> {
        self.ensure_active()?;
        self.validate_dims(width, height, scale_factor)?;
        if let Some(desc) = self.descriptor.as_mut() {
            desc.width = width;
            desc.height = height;
            desc.scale_factor = scale_factor;
        }
        // Pending pixels were rendered for the previous dimensions and can no
        // longer be presented honestly.
        self.pending = None;
        Ok(())
    }

    fn present_frame(&mut self, rgba: &[u8]) -> Result<GpuSurfaceFrame, GpuSurfaceError> {
        self.ensure_active()?;
        let descriptor = self
            .descriptor
            .as_ref()
            .ok_or(GpuSurfaceError::NotInitialized)?
            .clone();
        let expected = descriptor.expected_rgba_len().ok_or_else(|| {
            GpuSurfaceError::InvalidFrame("frame size overflows".to_string())
        })?;
        if rgba.len() != expected {
            return Err(GpuSurfaceError::InvalidFrame(format!(
                "expected {expected} bytes for {}x{} rgba8888, got {}",
                descriptor.width,
                descriptor.height,
                rgba.len()
            )));
        }
        if self.pending.is_some() {
            self.dropped_frames = self.dropped_frames.saturating_add(1);
        }
        self.next_seq = self.next_seq.saturating_add(1);
        let frame = GpuSurfaceFrame {
            seq: self.next_seq,
            width: descriptor.width,
            height: descriptor.height,
            rgba: Some(rgba.to_vec()),
            texture_id: None,
            bytes: rgba.len(),
        };
        self.presented_frames = self.presented_frames.saturating_add(1);
        self.pending = Some(frame.clone());
        Ok(frame)
    }

    fn capabilities(&self) -> GpuSurfaceCapabilities {
        let base = GpuSurfaceCapabilities::offscreen_readback(
            self.platform.clone(),
            self.max_dimension,
        );
        if self.shutdown {
            GpuSurfaceCapabilities {
                available: false,
                texture_embedding: false,
                zero_copy: false,
                platform: self.platform.clone(),
                backend: "offscreen-readback".to_string(),
                reason: Some("surface has been shut down".to_string()),
                max_dimension: 0,
            }
        } else {
            base
        }
    }

    fn recover_device(&mut self) -> Result<(), GpuSurfaceError> {
        self.ensure_active()?;
        // Pending pixels may reference a lost device; drop them without ack.
        self.pending = None;
        self.device_epoch = self.device_epoch.saturating_add(1);
        Ok(())
    }

    fn shutdown(&mut self) -> Result<(), GpuSurfaceError> {
        self.pending = None;
        self.initialized = false;
        self.shutdown = true;
        Ok(())
    }

    fn kind(&self) -> GpuSurfaceKind {
        GpuSurfaceKind::OffscreenReadback
    }
}

/// Result of a registry selection, including an honest fallback explanation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GpuSurfaceSelection {
    pub kind: GpuSurfaceKind,
    pub capabilities: GpuSurfaceCapabilities,
    pub fallback: bool,
    pub fallback_reason: Option<String>,
}

/// Capability registry that chooses a presentation path and validates claims.
#[derive(Debug, Clone)]
pub struct GpuSurfaceRegistry {
    capabilities: HashMap<GpuSurfaceKind, GpuSurfaceCapabilities>,
}

impl Default for GpuSurfaceRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl GpuSurfaceRegistry {
    /// Creates a registry pre-registered with the always-available portable
    /// offscreen readback surface and no native texture embedding.
    pub fn new() -> Self {
        let mut registry = Self {
            capabilities: HashMap::new(),
        };
        registry.register(
            GpuSurfaceKind::OffscreenReadback,
            GpuSurfaceCapabilities::offscreen_readback("portable", DEFAULT_MAX_DIMENSION),
        );
        registry
    }

    /// Register (or replace) the capability report for a surface kind. The
    /// report is sanitized: zero-copy is never claimed without texture
    /// embedding, and unavailable backends must carry a reason.
    pub fn register(&mut self, kind: GpuSurfaceKind, capabilities: GpuSurfaceCapabilities) {
        let mut caps = capabilities.sanitized();
        if kind == GpuSurfaceKind::OffscreenReadback {
            caps.texture_embedding = false;
            caps.zero_copy = false;
        }
        if kind == GpuSurfaceKind::NativeTexture && !caps.texture_embedding {
            caps.zero_copy = false;
            if caps.available {
                caps.available = false;
                if caps.reason.as_deref().map(str::trim).unwrap_or("").is_empty() {
                    caps.reason = Some("native texture embedding is not supported".to_string());
                }
            }
        }
        self.capabilities.insert(kind, caps);
    }

    pub fn capabilities_for(&self, kind: GpuSurfaceKind) -> GpuSurfaceCapabilities {
        self.capabilities
            .get(&kind)
            .cloned()
            .unwrap_or_else(|| match kind {
                GpuSurfaceKind::OffscreenReadback => GpuSurfaceCapabilities::unavailable(
                    "portable",
                    "offscreen-readback",
                    "offscreen readback surface is not registered",
                ),
                GpuSurfaceKind::NativeTexture => GpuSurfaceCapabilities::unavailable(
                    "portable",
                    "native-texture",
                    "native texture surface is not registered",
                ),
            })
    }

    /// Select the requested kind, falling back to offscreen readback when a
    /// native texture surface is unavailable or cannot embed a texture. Never
    /// claims a capability that the registry does not report.
    pub fn select(&self, desired: GpuSurfaceKind) -> GpuSurfaceSelection {
        match desired {
            GpuSurfaceKind::OffscreenReadback => {
                let caps = self.capabilities_for(GpuSurfaceKind::OffscreenReadback);
                GpuSurfaceSelection {
                    kind: GpuSurfaceKind::OffscreenReadback,
                    fallback_reason: if caps.available {
                        None
                    } else {
                        caps.reason.clone()
                    },
                    fallback: false,
                    capabilities: caps,
                }
            }
            GpuSurfaceKind::NativeTexture => {
                let native = self.capabilities_for(GpuSurfaceKind::NativeTexture);
                if native.available && native.texture_embedding {
                    return GpuSurfaceSelection {
                        kind: GpuSurfaceKind::NativeTexture,
                        capabilities: native,
                        fallback: false,
                        fallback_reason: None,
                    };
                }
                let native_reason = if !native.available {
                    native
                        .reason
                        .clone()
                        .filter(|r| !r.trim().is_empty())
                        .unwrap_or_else(|| "native texture surface is unavailable".to_string())
                } else {
                    "native texture embedding is not supported".to_string()
                };
                let offscreen = self.capabilities_for(GpuSurfaceKind::OffscreenReadback);
                if offscreen.available {
                    GpuSurfaceSelection {
                        kind: GpuSurfaceKind::OffscreenReadback,
                        capabilities: offscreen,
                        fallback: true,
                        fallback_reason: Some(format!(
                            "native texture unavailable ({native_reason}); using offscreen readback"
                        )),
                    }
                } else {
                    let offscreen_reason = offscreen
                        .reason
                        .clone()
                        .filter(|r| !r.trim().is_empty())
                        .unwrap_or_else(|| "offscreen readback surface is unavailable".to_string());
                    GpuSurfaceSelection {
                        kind: GpuSurfaceKind::OffscreenReadback,
                        capabilities: GpuSurfaceCapabilities::unavailable(
                            offscreen.platform.clone(),
                            "unavailable",
                            format!(
                                "native texture unavailable ({native_reason}); offscreen readback unavailable ({offscreen_reason})"
                            ),
                        ),
                        fallback: true,
                        fallback_reason: Some(format!(
                            "no gpu surface path available: native ({native_reason}); offscreen ({offscreen_reason})"
                        )),
                    }
                }
            }
        }
    }

    /// Create a Rust-owned surface for the selected kind. Native textures are
    /// owned by the platform plugin and cannot be created by this pure-Rust
    /// abstraction.
    pub fn create(&self, kind: GpuSurfaceKind) -> Result<Box<dyn GpuSurfaceTrait>, GpuSurfaceError> {
        let caps = self.capabilities_for(kind);
        if !caps.available {
            return Err(GpuSurfaceError::Unavailable(
                caps.reason
                    .unwrap_or_else(|| format!("{kind} surface is unavailable")),
            ));
        }
        match kind {
            GpuSurfaceKind::OffscreenReadback => Ok(Box::new(OffscreenGpuSurface::with_platform(
                caps.max_dimension,
                caps.platform,
            ))),
            GpuSurfaceKind::NativeTexture => Err(GpuSurfaceError::Unsupported(
                "native texture surfaces are owned by the platform plugin".to_string(),
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn desc() -> GpuSurfaceDescriptor {
        GpuSurfaceDescriptor::new(4, 2, 1.0, "test")
    }

    fn rgba_for(d: &GpuSurfaceDescriptor, fill: u8) -> Vec<u8> {
        vec![fill; d.expected_rgba_len().unwrap()]
    }

    fn ready_surface() -> OffscreenGpuSurface {
        let mut surface = OffscreenGpuSurface::with_platform(64, "linux");
        surface.initialize(desc()).unwrap();
        surface
    }

    #[test]
    fn offscreen_capabilities_are_honest() {
        let surface = OffscreenGpuSurface::with_platform(64, "linux");
        let caps = surface.capabilities();
        assert!(caps.available);
        assert!(!caps.texture_embedding);
        assert!(!caps.zero_copy);
        assert_eq!(caps.platform, "linux");
        assert_eq!(caps.backend, "offscreen-readback");
        assert_eq!(caps.reason, None);
        assert_eq!(caps.max_dimension, 64);

        let mut surface = ready_surface();
        surface.shutdown().unwrap();
        let caps = surface.capabilities();
        assert!(!caps.available);
        assert!(caps.reason.as_deref().unwrap().contains("shut down"));
    }

    #[test]
    fn offscreen_initialize_validates_descriptor() {
        let mut surface = OffscreenGpuSurface::new(32);
        assert_eq!(
            surface.present_frame(&[0; 32]),
            Err(GpuSurfaceError::NotInitialized)
        );
        let too_wide = GpuSurfaceDescriptor::new(33, 2, 1.0, "wide");
        assert!(matches!(
            surface.initialize(too_wide),
            Err(GpuSurfaceError::InvalidDescriptor(_))
        ));
        let bad_scale = GpuSurfaceDescriptor::new(4, 2, 0.0, "scale");
        assert!(matches!(
            surface.initialize(bad_scale),
            Err(GpuSurfaceError::InvalidDescriptor(_))
        ));
        let bad_label = GpuSurfaceDescriptor::new(4, 2, 1.0, "   ");
        assert!(matches!(
            surface.initialize(bad_label),
            Err(GpuSurfaceError::InvalidDescriptor(_))
        ));
        surface.initialize(desc()).unwrap();
        assert!(surface.is_initialized());
        assert_eq!(surface.descriptor(), Some(&desc()));
    }

    #[test]
    fn offscreen_present_latest_frame_drop_and_ack() {
        let mut surface = ready_surface();
        let d = desc();
        let f1 = surface.present_frame(&rgba_for(&d, 1)).unwrap();
        assert_eq!(f1.seq, 1);
        assert_eq!(f1.width, 4);
        assert_eq!(f1.height, 2);
        assert_eq!(f1.bytes, 32);
        assert_eq!(f1.rgba.as_deref(), Some(rgba_for(&d, 1).as_slice()));
        assert_eq!(f1.texture_id, None);
        assert!(f1.is_readback());
        assert_eq!(surface.pending_seq(), Some(1));

        // Second frame arrives before ack: latest wins, old frame dropped.
        let f2 = surface.present_frame(&rgba_for(&d, 2)).unwrap();
        assert_eq!(f2.seq, 2);
        assert_eq!(surface.dropped_frames(), 1);
        assert_eq!(surface.pending_seq(), Some(2));
        assert_eq!(surface.acked_seq(), 0);
        assert_eq!(
            surface.pending_frame().unwrap().rgba.as_deref(),
            Some(rgba_for(&d, 2).as_slice())
        );

        // Stale ack for the dropped frame is ignored.
        assert!(!surface.ack_frame(1).unwrap());
        assert_eq!(surface.pending_seq(), Some(2));
        assert_eq!(surface.acked_seq(), 0);

        // Acking the latest clears the slot.
        assert!(surface.ack_frame(2).unwrap());
        assert_eq!(surface.pending_frame(), None);
        assert_eq!(surface.acked_seq(), 2);
        assert!(!surface.ack_frame(2).unwrap());

        // Sequences remain monotonic after ack.
        let f3 = surface.present_frame(&rgba_for(&d, 3)).unwrap();
        assert_eq!(f3.seq, 3);
        assert_eq!(surface.presented_frames(), 3);
    }

    #[test]
    fn offscreen_rejects_wrong_frame_size() {
        let mut surface = ready_surface();
        assert!(matches!(
            surface.present_frame(&[0; 31]),
            Err(GpuSurfaceError::InvalidFrame(_))
        ));
        assert!(matches!(
            surface.present_frame(&[0; 33]),
            Err(GpuSurfaceError::InvalidFrame(_))
        ));
        assert_eq!(surface.pending_frame(), None);
        assert_eq!(surface.presented_frames(), 0);
    }

    #[test]
    fn offscreen_resize_clears_pending_and_updates_dimensions() {
        let mut surface = ready_surface();
        let d = desc();
        surface.present_frame(&rgba_for(&d, 7)).unwrap();
        surface.resize(6, 3, 2.0).unwrap();
        assert_eq!(surface.pending_frame(), None);
        assert_eq!(surface.descriptor().unwrap().width, 6);
        assert_eq!(surface.descriptor().unwrap().height, 3);
        assert_eq!(surface.descriptor().unwrap().scale_factor, 2.0);
        assert!(matches!(
            surface.resize(0, 3, 1.0),
            Err(GpuSurfaceError::InvalidDescriptor(_))
        ));
        assert!(matches!(
            surface.resize(65, 3, 1.0),
            Err(GpuSurfaceError::InvalidDescriptor(_))
        ));
        let f = surface.present_frame(&vec![9; 6 * 3 * 4]).unwrap();
        assert_eq!(f.seq, 2);
        assert_eq!(f.width, 6);
        assert_eq!(f.height, 3);
    }

    #[test]
    fn offscreen_recover_device_clears_pending_and_keeps_sequence() {
        let mut surface = ready_surface();
        let d = desc();
        surface.present_frame(&rgba_for(&d, 1)).unwrap();
        let before = surface.last_seq();
        surface.recover_device().unwrap();
        assert_eq!(surface.device_epoch(), 1);
        assert_eq!(surface.pending_frame(), None);
        assert_eq!(surface.last_seq(), before);
        // Ack of a frame dropped by recovery is stale.
        assert!(!surface.ack_frame(before).unwrap());
        let f = surface.present_frame(&rgba_for(&d, 2)).unwrap();
        assert_eq!(f.seq, before + 1);
        // Surface still usable and still honestly offscreen.
        let caps = surface.capabilities();
        assert!(caps.available && !caps.texture_embedding && !caps.zero_copy);
    }

    #[test]
    fn offscreen_shutdown_is_terminal() {
        let mut surface = ready_surface();
        surface.present_frame(&vec![0; 32]).unwrap();
        surface.shutdown().unwrap();
        assert_eq!(surface.pending_frame(), None);
        assert_eq!(surface.present_frame(&vec![0; 32]), Err(GpuSurfaceError::Shutdown));
        assert_eq!(surface.resize(4, 2, 1.0), Err(GpuSurfaceError::Shutdown));
        assert_eq!(surface.recover_device(), Err(GpuSurfaceError::Shutdown));
        assert_eq!(surface.ack_frame(1), Err(GpuSurfaceError::Shutdown));
        assert_eq!(surface.initialize(desc()), Err(GpuSurfaceError::Shutdown));
        // Shutdown is idempotent.
        assert_eq!(surface.shutdown(), Ok(()));
    }

    #[test]
    fn capabilities_sanitize_overclaims() {
        let overclaimed = GpuSurfaceCapabilities {
            available: true,
            texture_embedding: false,
            zero_copy: true,
            platform: "linux".to_string(),
            backend: "mock".to_string(),
            reason: None,
            max_dimension: 4096,
        }
        .sanitized();
        assert!(!overclaimed.zero_copy);

        let missing_reason = GpuSurfaceCapabilities {
            available: false,
            texture_embedding: true,
            zero_copy: true,
            platform: "linux".to_string(),
            backend: "mock".to_string(),
            reason: Some("  ".to_string()),
            max_dimension: 4096,
        }
        .sanitized();
        assert!(!missing_reason.available);
        assert!(!missing_reason.texture_embedding);
        assert!(!missing_reason.zero_copy);
        assert!(missing_reason.reason.is_some());

        let zero_max = GpuSurfaceCapabilities {
            available: true,
            texture_embedding: true,
            zero_copy: true,
            platform: "linux".to_string(),
            backend: "mock".to_string(),
            reason: None,
            max_dimension: 0,
        }
        .sanitized();
        assert!(!zero_max.available);
        assert!(!zero_max.zero_copy);
        assert!(zero_max.reason.is_some());
    }

    #[test]
    fn registry_prefers_available_native_texture() {
        let mut registry = GpuSurfaceRegistry::new();
        registry.register(
            GpuSurfaceKind::NativeTexture,
            GpuSurfaceCapabilities {
                available: true,
                texture_embedding: true,
                zero_copy: true,
                platform: "linux".to_string(),
                backend: "flutter-texture".to_string(),
                reason: None,
                max_dimension: 8192,
            },
        );
        let selected = registry.select(GpuSurfaceKind::NativeTexture);
        assert_eq!(selected.kind, GpuSurfaceKind::NativeTexture);
        assert!(!selected.fallback);
        assert_eq!(selected.fallback_reason, None);
        assert!(selected.capabilities.texture_embedding);
        assert!(selected.capabilities.zero_copy);
    }

    #[test]
    fn registry_falls_back_to_offscreen_when_native_unavailable() {
        let mut registry = GpuSurfaceRegistry::new();
        registry.register(
            GpuSurfaceKind::NativeTexture,
            GpuSurfaceCapabilities::unavailable(
                "linux",
                "flutter-texture",
                "no GL texture bridge",
            ),
        );
        let selected = registry.select(GpuSurfaceKind::NativeTexture);
        assert_eq!(selected.kind, GpuSurfaceKind::OffscreenReadback);
        assert!(selected.fallback);
        let reason = selected.fallback_reason.unwrap();
        assert!(reason.contains("no GL texture bridge"));
        assert!(reason.contains("offscreen"));
        assert!(!selected.capabilities.texture_embedding);
        assert!(!selected.capabilities.zero_copy);

        // No native registration at all behaves the same way.
        let selected = GpuSurfaceRegistry::new().select(GpuSurfaceKind::NativeTexture);
        assert_eq!(selected.kind, GpuSurfaceKind::OffscreenReadback);
        assert!(selected.fallback);
        assert!(selected.fallback_reason.unwrap().contains("not registered"));
    }

    #[test]
    fn registry_demotes_native_without_texture_embedding() {
        let mut registry = GpuSurfaceRegistry::new();
        registry.register(
            GpuSurfaceKind::NativeTexture,
            GpuSurfaceCapabilities {
                available: true,
                texture_embedding: false,
                zero_copy: true,
                platform: "linux".to_string(),
                backend: "broken".to_string(),
                reason: None,
                max_dimension: 4096,
            },
        );
        let caps = registry.capabilities_for(GpuSurfaceKind::NativeTexture);
        assert!(!caps.available);
        assert!(!caps.zero_copy);
        assert!(caps.reason.unwrap().contains("embedding"));
        let selected = registry.select(GpuSurfaceKind::NativeTexture);
        assert_eq!(selected.kind, GpuSurfaceKind::OffscreenReadback);
        assert!(selected.fallback);
    }

    #[test]
    fn registry_reports_when_both_paths_unavailable() {
        let mut registry = GpuSurfaceRegistry::new();
        registry.register(
            GpuSurfaceKind::OffscreenReadback,
            GpuSurfaceCapabilities::unavailable("linux", "offscreen-readback", "out of memory"),
        );
        let selected = registry.select(GpuSurfaceKind::NativeTexture);
        assert!(!selected.capabilities.available);
        assert_eq!(selected.kind, GpuSurfaceKind::OffscreenReadback);
        assert!(selected.fallback);
        let reason = selected.fallback_reason.unwrap();
        assert!(reason.contains("out of memory"));
        assert!(reason.contains("not registered"));
        assert!(matches!(
            registry.create(selected.kind),
            Err(GpuSurfaceError::Unavailable(_))
        ));
    }

    #[test]
    fn registry_create_offscreen_surface_and_reject_native() {
        let mut registry = GpuSurfaceRegistry::new();
        registry.register(
            GpuSurfaceKind::NativeTexture,
            GpuSurfaceCapabilities {
                available: true,
                texture_embedding: true,
                zero_copy: false,
                platform: "linux".to_string(),
                backend: "flutter-texture".to_string(),
                reason: None,
                max_dimension: 2048,
            },
        );
        let mut surface = registry
            .create(GpuSurfaceKind::OffscreenReadback)
            .unwrap();
        assert_eq!(surface.kind(), GpuSurfaceKind::OffscreenReadback);
        assert_eq!(surface.capabilities().max_dimension, DEFAULT_MAX_DIMENSION);
        surface.initialize(desc()).unwrap();
        let frame = surface.present_frame(&vec![0; 32]).unwrap();
        assert_eq!(frame.seq, 1);
        assert!(matches!(
            registry.create(GpuSurfaceKind::NativeTexture),
            Err(GpuSurfaceError::Unsupported(_))
        ));
    }
}

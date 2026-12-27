//! Renderer-independent, typed display list.
//!
//! This is the Phase 1 rendering boundary between the layout engine and
//! renderer backends (Flutter `CustomPainter` adapter and the optional Rust
//! `wgpu` renderer). It intentionally carries typed Rust data instead of a
//! JSON string; the legacy `Scene` JSON/binary FFI remains supported as a
//! compatibility view constructed from the same layout output.
//!
//! Phase 1 keeps the existing rich `SceneBox` paint payload inside
//! [`PaintCommand::DrawBox`] so no paint feature is lost while the renderer
//! abstraction is introduced. Future phases can split individual paint
//! properties into finer-grained commands without changing HTML/CSS/layout
//! ownership.

use crate::scene::{BoxKind, Scene, SceneBox};

/// Version of the typed display-list format. Increment on breaking changes.
pub const DISPLAY_LIST_VERSION: u32 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResourceKind {
    Image,
    BackgroundImage,
    Video,
    Frame,
    Canvas,
    Font,
}

impl ResourceKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            ResourceKind::Image => "image",
            ResourceKind::BackgroundImage => "background_image",
            ResourceKind::Video => "video",
            ResourceKind::Frame => "frame",
            ResourceKind::Canvas => "canvas",
            ResourceKind::Font => "font",
        }
    }
}

/// A resource referenced by a paint command. Resource IDs are stable within a
/// display list; GPU backends can cache textures/shaders/fonts by ID.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResourceEntry {
    pub id: u32,
    pub kind: ResourceKind,
    pub uri: String,
}

/// Aggregate command statistics; renderer backends report their own timings in
/// addition to these counts so benchmark tooling can compare work performed.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct DisplayListStats {
    pub commands: usize,
    pub boxes: usize,
    pub resources: usize,
    pub text_boxes: usize,
    pub image_boxes: usize,
    pub canvas_boxes: usize,
    pub path_boxes: usize,
    pub clipped_boxes: usize,
    pub transformed_boxes: usize,
}

/// Typed paint command.
///
/// `DrawBox` carries the full typed scene box used by the current layout
/// engine (rect/text/image/control/canvas/SVG paint). The layer/clip commands
/// are explicit boundary markers for the new renderer and for future
/// incremental paint lists.
#[derive(Debug, Clone, PartialEq)]
pub enum PaintCommand {
    /// Push a rectangular clip with optional rounded corners `[tl,tr,br,bl]`.
    ClipRect {
        box_id: u32,
        rect: [f32; 4],
        corners: [f32; 4],
    },
    /// Push a 2D affine transform around `origin` (same convention as
    /// `SceneBox.tf`: `[a,b,c,d,tx,ty]`).
    PushTransform {
        box_id: u32,
        tf: [f32; 6],
        origin: [f32; 2],
    },
    /// Draw one typed scene box (its kind-specific paint data is included).
    DrawBox(SceneBox),
    /// Restore clip/transform/opacity state (paired with Clip/PushTransform).
    PopLayer { box_id: u32 },
}

/// Typed rendering output produced from layout and consumed by every renderer
/// backend without JSON serialization.
#[derive(Debug, Clone, PartialEq)]
pub struct DisplayList {
    pub version: u32,
    pub width: f32,
    pub height: f32,
    pub background: String,
    pub commands: Vec<PaintCommand>,
    pub resources: Vec<ResourceEntry>,
    pub stats: DisplayListStats,
}

impl DisplayList {
    pub fn empty(width: f32, height: f32) -> Self {
        DisplayList {
            version: DISPLAY_LIST_VERSION,
            width,
            height,
            background: String::new(),
            commands: Vec::new(),
            resources: Vec::new(),
            stats: DisplayListStats::default(),
        }
    }

    /// Converts the existing layout scene into the typed display list.
    ///
    /// This is a lossless view of the current box paint data: Flutter's
    /// `ScenePainter` can still consume `Scene`, while the wgpu/offscreen
    /// backend consumes the exact same `DisplayList`.
    pub fn from_scene(scene: &Scene) -> Self {
        let mut commands = Vec::with_capacity(scene.boxes.len());
        let mut resources: Vec<ResourceEntry> = Vec::new();
        let mut stats = DisplayListStats::default();
        let mut next_resource_id: u32 = 1;

        for b in &scene.boxes {
            // Clip/transform markers are emitted around boxes with explicit
            // clip/transform metadata so future backends can build a real
            // layer tree without re-deriving it from box fields.
            let needs_clip = b.meta.clip.is_some();
            let needs_tf = b.tf[0] != 1.0
                || b.tf[1] != 0.0
                || b.tf[2] != 0.0
                || b.tf[3] != 1.0
                || b.tf[4] != 0.0
                || b.tf[5] != 0.0;
            if let Some(rect) = b.meta.clip {
                let corners = b.meta.clip_corners.unwrap_or([0.0; 4]);
                commands.push(PaintCommand::ClipRect {
                    box_id: b.id,
                    rect,
                    corners,
                });
                stats.clipped_boxes += 1;
            }
            if needs_tf {
                commands.push(PaintCommand::PushTransform {
                    box_id: b.id,
                    tf: b.tf,
                    origin: [b.x + b.w * 0.5, b.y + b.h * 0.5],
                });
                stats.transformed_boxes += 1;
            }
            commands.push(PaintCommand::DrawBox(b.clone()));
            if needs_tf {
                commands.push(PaintCommand::PopLayer { box_id: b.id });
            }
            if needs_clip {
                commands.push(PaintCommand::PopLayer { box_id: b.id });
            }

            stats.boxes += 1;
            match &b.kind {
                BoxKind::Text { .. } => stats.text_boxes += 1,
                BoxKind::Image { .. } => stats.image_boxes += 1,
                BoxKind::Canvas { .. } => stats.canvas_boxes += 1,
                BoxKind::Svg { .. } => stats.path_boxes += 1,
                _ => {}
            }

            // Resource table: images, background images, videos, frames and
            // canvas command payloads. Deduplicated by (kind, URI).
            let mut push_resource = |kind: ResourceKind, uri: &str| {
                if uri.is_empty() {
                    return;
                }
                if resources
                    .iter()
                    .any(|r| r.kind == kind && r.uri == uri)
                {
                    return;
                }
                resources.push(ResourceEntry {
                    id: next_resource_id,
                    kind,
                    uri: uri.to_string(),
                });
                next_resource_id += 1;
            };
            match &b.kind {
                BoxKind::Image { src, .. } => push_resource(ResourceKind::Image, src),
                BoxKind::Video { src } => push_resource(ResourceKind::Video, src),
                BoxKind::Frame { src, srcdoc, .. } => {
                    if src.is_empty() {
                        if let Some(doc) = srcdoc {
                            push_resource(ResourceKind::Frame, doc);
                        }
                    } else {
                        push_resource(ResourceKind::Frame, src);
                    }
                }
                BoxKind::Canvas { commands } => {
                    if !commands.is_empty() {
                        push_resource(ResourceKind::Canvas, commands);
                    }
                }
                _ => {}
            }
            if let Some(bg) = &b.bg_image {
                push_resource(ResourceKind::BackgroundImage, bg);
            }
        }

        stats.commands = commands.len();
        stats.resources = resources.len();
        DisplayList {
            version: DISPLAY_LIST_VERSION,
            width: scene.width,
            height: scene.height,
            background: scene.background.clone(),
            commands,
            resources,
            stats,
        }
    }

    /// Borrow every drawn box in paint order.
    pub fn boxes(&self) -> impl Iterator<Item = &SceneBox> {
        self.commands.iter().filter_map(|c| match c {
            PaintCommand::DrawBox(b) => Some(b),
            _ => None,
        })
    }

    /// Validates invariants required by renderer backends before use.
    pub fn validate(&self) -> Result<(), String> {
        if self.version != DISPLAY_LIST_VERSION {
            return Err(format!(
                "unsupported display list version {} (expected {})",
                self.version, DISPLAY_LIST_VERSION
            ));
        }
        if !self.width.is_finite()
            || !self.height.is_finite()
            || self.width < 0.0
            || self.height < 0.0
        {
            return Err("display list dimensions must be finite and non-negative".into());
        }
        if self.width > 1_000_000.0 || self.height > 1_000_000.0 {
            return Err("display list dimensions exceed safety limit".into());
        }
        let mut depth: i32 = 0;
        for (idx, c) in self.commands.iter().enumerate() {
            match c {
                PaintCommand::ClipRect { rect, corners, .. } => {
                    if rect.iter().any(|v| !v.is_finite())
                        || corners.iter().any(|v| !v.is_finite())
                    {
                        return Err(format!("non-finite clip command at index {idx}"));
                    }
                    depth += 1;
                }
                PaintCommand::PushTransform { tf, origin, .. } => {
                    if tf.iter().any(|v| !v.is_finite())
                        || origin.iter().any(|v| !v.is_finite())
                    {
                        return Err(format!("non-finite transform command at index {idx}"));
                    }
                    depth += 1;
                }
                PaintCommand::DrawBox(b) => {
                    if !b.x.is_finite()
                        || !b.y.is_finite()
                        || !b.w.is_finite()
                        || !b.h.is_finite()
                    {
                        return Err(format!("non-finite box geometry at index {idx}"));
                    }
                }
                PaintCommand::PopLayer { .. } => {
                    depth -= 1;
                    if depth < 0 {
                        return Err(format!("unbalanced PopLayer at index {idx}"));
                    }
                }
            }
        }
        if depth != 0 {
            return Err("unclosed clip/transform layer in display list".into());
        }
        Ok(())
    }

    /// Compact JSON metadata for FFI/diagnostics (not a replacement for the
    /// typed struct; does not serialize box paint data).
    pub fn metadata_json(&self) -> String {
        format!(
            "{{\"version\":{},\"width\":{:.3},\"height\":{:.3},\"background\":\"{}\",\"commands\":{},\"boxes\":{},\"resources\":{},\"textBoxes\":{},\"imageBoxes\":{},\"canvasBoxes\":{},\"pathBoxes\":{}}}",
            self.version,
            self.width,
            self.height,
            crate::json::escape(&self.background),
            self.stats.commands,
            self.stats.boxes,
            self.stats.resources,
            self.stats.text_boxes,
            self.stats.image_boxes,
            self.stats.canvas_boxes,
            self.stats.path_boxes,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::html::Document;
    use crate::layout::layout_with_css_sized;

    fn demo_scene() -> Scene {
        let doc = Document::parse(
            "<html><body><div style=\"background-color:#ff0000;width:100px;height:50px\"></div><img src=\"a.png\" width=\"20\" height=\"20\"><svg width=\"10\" height=\"10\"><path d=\"M0 0 L10 10\" stroke=\"black\"/></svg><p>hello</p></body></html>",
        );
        layout_with_css_sized(&doc, 390.0, 844.0, "")
    }

    #[test]
    fn converts_scene_to_typed_commands_resources_and_stats() {
        let scene = demo_scene();
        let dl = DisplayList::from_scene(&scene);
        assert_eq!(dl.version, DISPLAY_LIST_VERSION);
        assert_eq!(dl.width, scene.width);
        assert_eq!(dl.stats.boxes, scene.boxes.len());
        assert!(dl.stats.text_boxes >= 1);
        assert!(dl.stats.image_boxes >= 1);
        assert!(dl.stats.path_boxes >= 1);
        assert!(dl.commands.iter().any(|c| matches!(c, PaintCommand::DrawBox(_))));
        assert!(dl.resources.iter().any(|r| r.kind == ResourceKind::Image && r.uri == "a.png"));
        assert_eq!(dl.resources.len(), dl.stats.resources);
        assert_eq!(dl.boxes().count(), scene.boxes.len());
        dl.validate().expect("valid display list");
    }

    #[test]
    fn clip_and_transform_commands_are_balanced_and_validated() {
        let mut scene = demo_scene();
        if let Some(b) = scene.boxes.first_mut() {
            b.meta.clip = Some([0.0, 0.0, 100.0, 100.0]);
            b.tf = [1.0, 0.0, 0.0, 1.0, 10.0, 5.0];
        }
        let dl = DisplayList::from_scene(&scene);
        assert!(dl.commands.iter().any(|c| matches!(c, PaintCommand::ClipRect { .. })));
        assert!(dl.commands.iter().any(|c| matches!(c, PaintCommand::PushTransform { .. })));
        assert!(dl.stats.clipped_boxes >= 1);
        assert!(dl.stats.transformed_boxes >= 1);
        dl.validate().unwrap();

        let mut bad = dl.clone();
        bad.commands.push(PaintCommand::PopLayer { box_id: 0 });
        assert!(bad.validate().is_err());

        let mut nonfinite = dl.clone();
        nonfinite.width = f32::NAN;
        assert!(nonfinite.validate().is_err());
    }

    #[test]
    fn metadata_json_is_balanced_and_bounded() {
        let dl = DisplayList::from_scene(&demo_scene());
        let json = dl.metadata_json();
        assert!(json.starts_with('{') && json.ends_with('}'));
        assert!(json.contains("\"version\":1"));
        assert!(json.contains("\"boxes\":"));
        assert!(!json.contains("boxPaint"));
    }
}

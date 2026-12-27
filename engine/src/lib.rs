//! Rust browser engine core (embedded in the Flutter shell via dart:ffi).
//!
//! Pipeline:
//!   HTML bytes -> DOM (html.rs) -> block layout (layout.rs) -> scene JSON (scene.rs)
//!   media: FFmpeg subprocess -> RGBA frames (media.rs) -> painted by the embedder
//!   extensions: network rules + content-script registry (ext.rs)

pub mod display_list;
pub mod drm;
pub mod ext;
pub mod ffi;
pub mod html;
pub mod js;
pub mod json;
pub mod layout;
pub mod media;
pub mod renderer;
pub mod renderer_ffi;
pub mod scene;
#[cfg(feature = "wgpu")]
pub mod renderer_wgpu;

#[cfg(test)]
mod integration_tests {
    use crate::html::Document;
    use crate::layout::layout;

    const PAGE: &str = r#"
    <!doctype html>
    <html>
      <head><title>Demo</title><style>.x { color: red }</style></head>
      <body>
        <h1>Rust Engine Demo</h1>
        <p class="lead">Flutter shell &middot; Rust engine &middot; FFmpeg decode</p>
        <video src="demo.mp4" width="360" height="202"></video>
        <p>Some text after the video.</p>
        <div style="height: 120px; background-color:#1b2430; border-radius:16px"></div>
        <h2>Extensions</h2>
        <p>Rules and scripts are registered inside the engine.</p>
      </body>
    </html>
    "#;

    #[test]
    fn full_pipeline_produces_valid_scene() {
        let doc = Document::parse(PAGE);
        let scene = layout(&doc, 390.0);
        assert_eq!(scene.video_src(), Some("demo.mp4"));
        assert!(scene.boxes.len() >= 6);
        assert!(scene.height > 400.0);
        // 360px-wide video clamps to content width (390 - 32 = 358).
        let video = scene
            .boxes
            .iter()
            .find(|b| matches!(b.kind, crate::scene::BoxKind::Video { .. }))
            .unwrap();
        assert_eq!(video.w, 358.0);
        assert!(video.x >= 0.0 && video.x + video.w <= 390.0);
        let json = scene.to_json();
        // Parseable shape: balanced braces and quotes.
        assert_eq!(json.matches('{').count(), json.matches('}').count());
        assert!(json.contains("\"height\":"));
    }

    #[test]
    fn viewport_resize_reflows_width() {
        let doc = Document::parse(PAGE);
        let narrow = layout(&doc, 320.0);
        let wide = layout(&doc, 800.0);
        assert_eq!(narrow.width, 320.0);
        assert_eq!(wide.width, 800.0);
        let narrow_video = narrow
            .boxes
            .iter()
            .find(|b| matches!(b.kind, crate::scene::BoxKind::Video { .. }))
            .unwrap();
        // 360px-wide video clamps to narrow content width (320 - 32 = 288).
        assert_eq!(narrow_video.w, 288.0);
    }
}

#[cfg(feature = "wgpu")]
pub mod text_engine;
#[cfg(feature = "wgpu")]
pub mod image_cache;
#[cfg(feature = "wgpu")]
pub mod path_tessellator;
#[cfg(feature = "wgpu")]
pub mod gpu_surface;

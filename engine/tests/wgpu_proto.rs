//! Phase 1/2 wgpu offscreen prototype integration gate.
//!
//! Run with: `cargo test --features wgpu --test wgpu_proto`
//! Skips with a clear message only when the host truly has no wgpu adapter;
//! in this workspace Mesa lavapipe (Vulkan CPU) is expected to run the test.

#![cfg(feature = "wgpu")]

use webengine::display_list::DisplayList;
use webengine::renderer::{FrameInfo, Renderer, RendererConfig, RendererStatus};
use webengine::renderer_wgpu::{probe_info, save_rgba_ppm, WgpuRenderer};
use webengine::scene::{BoxKind, BoxMeta, Scene, SceneBox};

fn block_box(id: u32, x: f32, y: f32, w: f32, h: f32, bg: &str) -> SceneBox {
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
        meta: BoxMeta::default(),
        kind: BoxKind::Block {
            bg: Some(bg.into()),
            gradient: None,
            radius: 0.0,
            border: None,
            shadow: false,
        },
    }
}

#[test]
fn wgpu_offscreen_prototype_renders_resizes_recovers_and_cleans_up() {
    let probe = probe_info();
    if probe.fallback_reason.is_some() {
        eprintln!("SKIP wgpu prototype: {}", probe.fallback_reason.unwrap());
        return;
    }
    let mut r = WgpuRenderer::new().expect("constructor");
    let info = r
        .initialize(RendererConfig {
            width: 320,
            height: 240,
            ..Default::default()
        })
        .expect("initialize adapter/device");
    assert!(info.capabilities.gpu_rendering);
    assert!(info.capabilities.offscreen_readback);
    assert!(info.backend.starts_with("wgpu_"));

    let mut scene = Scene::empty(320.0);
    scene.height = 240.0;
    scene.background = "#ffffff".into();
    scene.boxes.push(block_box(1, 20.0, 20.0, 80.0, 60.0, "#ff0000"));
    scene.boxes.push(block_box(2, 140.0, 20.0, 80.0, 60.0, "#0000ff"));
    let dl = DisplayList::from_scene(&scene);
    dl.validate().unwrap();

    let stats = r
        .render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 })
        .expect("render");
    assert!(stats.primitives >= 2);
    assert_eq!(stats.readback_bytes, 320 * 240 * 4);
    let rgba = r.last_rgba().expect("rgba readback");
    let px = |x: usize, y: usize| {
        let i = (y * 320 + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    assert_eq!(px(2, 2), [255, 255, 255, 255]);
    assert_eq!(px(40, 40), [255, 0, 0, 255]);
    assert_eq!(px(160, 40), [0, 0, 255, 255]);

    let out = std::env::temp_dir().join("rust_browser_wgpu_proto_test.ppm");
    save_rgba_ppm(&out, 320, 240, rgba).expect("save ppm output");
    assert!(out.metadata().map(|m| m.len() > 2000).unwrap_or(false));
    let _ = std::fs::remove_file(&out);

    r.resize(640, 480, 1.0).expect("resize");
    let stats2 = r
        .render(&dl, FrameInfo { frame_index: 2, time_ms: 1.0 })
        .expect("render after resize");
    assert_eq!(r.last_size(), Some((640, 480)));
    assert_eq!(stats2.readback_bytes, 640 * 480 * 4);

    r.simulate_device_lost_for_test();
    assert_eq!(r.poll_status(), RendererStatus::DeviceLost);
    assert!(r
        .render(&dl, FrameInfo { frame_index: 3, time_ms: 2.0 })
        .is_err());
    r.recover_device().expect("device recovery");
    assert_eq!(r.poll_status(), RendererStatus::Ready);
    assert_eq!(r.recovery_count(), 1);
    let stats3 = r
        .render(&dl, FrameInfo { frame_index: 4, time_ms: 3.0 })
        .expect("render after recovery");
    assert_eq!(stats3.readback_bytes, 640 * 480 * 4);

    r.shutdown();
    assert_eq!(r.poll_status(), RendererStatus::ShuttingDown);
    assert!(r.render(&dl, FrameInfo::default()).is_err());
}

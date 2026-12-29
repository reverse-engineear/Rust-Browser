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

#[test]
fn wgpu_graphics_pipeline_features_and_resources() {
    use webengine::renderer::{
        FrameInfo, Renderer, RendererConfig, RendererStatus, ResourceId, TextureDesc,
    };
    use webengine::renderer_wgpu::{
        BlendMode, FillKind, ImageFit, PathTriangle, PrimitiveRect,
    };

    let probe = probe_info();
    if probe.fallback_reason.is_some() {
        eprintln!("SKIP wgpu graphics pipeline test: {}", probe.fallback_reason.unwrap());
        return;
    }
    let mut r = WgpuRenderer::new().expect("constructor");
    let info = r
        .initialize(RendererConfig { width: 320, height: 240, ..Default::default() })
        .expect("initialize");
    assert!(info.capabilities.supports_images);
    assert!(!info.capabilities.supports_text);

    // --- Upload an 8x8 RGBA texture with four 4x4 solid quadrants. ---
    let mut tex = Vec::with_capacity(8 * 8 * 4);
    for y in 0..8u32 {
        for x in 0..8u32 {
            let p = match (x < 4, y < 4) {
                (true, true) => [255, 0, 0, 255],
                (false, true) => [0, 255, 0, 255],
                (true, false) => [0, 0, 255, 255],
                (false, false) => [255, 255, 255, 255],
            };
            tex.extend_from_slice(&p);
        }
    }
    let tid = r.upload_rgba_texture(8, 8, &tex, "test://8x8").expect("upload texture");
    assert_eq!(r.texture_count(), 1);
    // Bad upload lengths/dims are rejected.
    assert!(r.upload_rgba_texture(8, 8, &tex[..10], "test://bad").is_err());
    assert!(r.upload_rgba_texture(0, 8, &[], "test://zero").is_err());

    // --- Scene exercising rounded/gradient/border/shadow/alpha/clip/tf/image. ---
    let mut scene = Scene::empty(320.0);
    scene.height = 240.0;
    scene.background = "#ffffff".into();
    let ident = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];
    let make_block = |id: u32, x: f32, y: f32, w: f32, h: f32| {
        let mut b = block_box(id, x, y, w, h, "#ff0000");
        b.tf = ident;
        b
    };
    // Rounded bordered gradient card.
    let mut card = make_block(1, 10.0, 10.0, 100.0, 60.0);
    card.kind = BoxKind::Block {
        bg: None,
        gradient: Some(("#ff0000".into(), "#0000ff".into())),
        radius: 12.0,
        border: Some(("#00ff00".into(), 3.0)),
        shadow: false,
    };
    scene.boxes.push(card);
    // Shadowed yellow card.
    let mut shadow = make_block(2, 130.0, 10.0, 80.0, 50.0);
    shadow.kind = BoxKind::Block {
        bg: Some("#ffcc00".into()),
        gradient: None,
        radius: 6.0,
        border: None,
        shadow: true,
    };
    scene.boxes.push(shadow);
    // Translucent red overlay.
    let mut translucent = make_block(3, 20.0, 90.0, 60.0, 40.0);
    translucent.kind = BoxKind::Block {
        bg: Some("rgba(255,0,0,0.5)".into()),
        gradient: None,
        radius: 0.0,
        border: None,
        shadow: false,
    };
    scene.boxes.push(translucent);
    // Clipped green block.
    let mut clipped = make_block(4, 100.0, 85.0, 100.0, 50.0);
    clipped.kind = BoxKind::Block {
        bg: Some("#00cc00".into()),
        gradient: None,
        radius: 0.0,
        border: None,
        shadow: false,
    };
    clipped.meta.clip = Some([120.0, 100.0, 60.0, 30.0]);
    scene.boxes.push(clipped);
    // Rotated purple block (30 degrees around box center).
    let ang: f32 = std::f32::consts::FRAC_PI_6;
    let mut rotated = make_block(5, 210.0, 100.0, 80.0, 30.0);
    rotated.tf = [ang.cos(), ang.sin(), -ang.sin(), ang.cos(), 0.0, 0.0];
    rotated.kind = BoxKind::Block {
        bg: Some("#9900ff".into()),
        gradient: None,
        radius: 0.0,
        border: None,
        shadow: false,
    };
    scene.boxes.push(rotated);
    // Per-corner radius block.
    let mut corners = make_block(6, 100.0, 150.0, 60.0, 40.0);
    corners.radius_corners = Some([0.0, 20.0, 0.0, 0.0]);
    corners.kind = BoxKind::Block {
        bg: Some("#ff00ff".into()),
        gradient: None,
        radius: 0.0,
        border: None,
        shadow: false,
    };
    scene.boxes.push(corners);
    // Button / Text / Input backgrounds.
    let mut button = make_block(7, 240.0, 150.0, 60.0, 30.0);
    button.kind = BoxKind::Button {
        label: "OK".into(),
        disabled: false,
        button_type: "button".into(),
        bg: Some("#ff8800".into()),
        color: Some("#000000".into()),
        border: Some("#0000ff".into()),
        radius: 6.0,
    };
    scene.boxes.push(button);
    let mut text = make_block(8, 170.0, 150.0, 60.0, 30.0);
    text.kind = BoxKind::Text {
        text: "hi".into(),
        font_size: 14.0,
        bold: false,
        color: "#000000".into(),
        bg: Some("#00ffff".into()),
        align: "left".into(),
        href: None,
        nowrap: true,
        italic: false,
        underline: false,
        strike: false,
        white_space: "normal".into(),
        line_clamp: None,
        ellipsis: false,
        letter_spacing: 0.0,
        word_spacing: 0.0,
        font_family: String::new(),
        radius: 0.0,
    };
    scene.boxes.push(text);
    let mut input = make_block(9, 170.0, 190.0, 60.0, 30.0);
    input.kind = BoxKind::Input {
        input_type: "text".into(),
        value: String::new(),
        placeholder: String::new(),
        checked: false,
        disabled: false,
        bg: Some("#ffff00".into()),
        color: Some("#000000".into()),
        border: Some("#000000".into()),
        radius: 4.0,
    };
    scene.boxes.push(input);
    // Image box using the uploaded texture.
    let mut img = make_block(10, 10.0, 150.0, 80.0, 80.0);
    img.meta.object_fit = Some("fill".into());
    img.kind = BoxKind::Image { src: "test://8x8".into(), alt: String::new() };
    scene.boxes.push(img);

    let dl = DisplayList::from_scene(&scene);
    dl.validate().unwrap();
    let stats = r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).expect("render scene");
    assert!(stats.draw_calls >= 1);
    assert!(stats.primitives >= 10);
    assert!(stats.textures_used >= 1);
    assert!(stats.vertices >= 12 * 6 / 2);
    let rgba = r.last_rgba().unwrap();
    let px = |x: usize, y: usize| -> [u8; 4] {
        let i = (y * 320 + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    // Rounded corner cut out, border green, vertical gradient red->blue.
    assert_eq!(px(11, 11), [255, 255, 255, 255]);
    assert_eq!(px(11, 40), [0, 255, 0, 255]);
    let gtop = px(60, 14);
    let gbot = px(60, 66);
    assert!(gtop[0] > 170 && gtop[2] < 90, "gradient top {gtop:?}");
    assert!(gbot[2] > 170 && gbot[0] < 90, "gradient bottom {gbot:?}");
    // Shadowed card center + soft shadow just outside bottom-right.
    assert_eq!(px(170, 35), [255, 204, 0, 255]);
    let shadow_px = px(213, 64);
    assert!(shadow_px[0] > 170 && shadow_px[0] < 253 && shadow_px[0] == shadow_px[1], "shadow {shadow_px:?}");
    // Translucent red 50% over white.
    let over = px(50, 110);
    assert!(over[0] == 255 && (over[1] as i32 - 127).abs() <= 3 && (over[2] as i32 - 127).abs() <= 3, "overlay {over:?}");
    // Clip rect: inside clip green, box area outside clip white.
    assert_eq!(px(150, 115), [0, 204, 0, 255]);
    assert_eq!(px(105, 95), [255, 255, 255, 255]);
    assert_eq!(px(190, 115), [255, 255, 255, 255]);
    // Rotated block center purple; point in unrotated box but outside rotated white.
    assert_eq!(px(250, 115), [153, 0, 255, 255]);
    assert_eq!(px(285, 104), [255, 255, 255, 255]);
    // Per-corner radius: top-left square magenta, top-right rounded white.
    assert_eq!(px(102, 152), [255, 0, 255, 255]);
    assert_eq!(px(158, 152), [255, 255, 255, 255]);
    // Control backgrounds + borders.
    assert_eq!(px(270, 165), [255, 136, 0, 255]);
    assert_eq!(px(240, 165), [0, 0, 255, 255]);
    assert_eq!(px(200, 165), [0, 255, 255, 255]);
    assert_eq!(px(200, 205), [255, 255, 0, 255]);
    // Uploaded texture quadrants.
    assert_eq!(px(30, 160), [255, 0, 0, 255]);
    assert_eq!(px(70, 160), [0, 255, 0, 255]);
    assert_eq!(px(30, 210), [0, 0, 255, 255]);
    assert_eq!(px(70, 210), [255, 255, 255, 255]);

    // --- Low-level primitives: radial gradient + blend modes. ---
    let radial = PrimitiveRect {
        rect: [20.0, 20.0, 80.0, 80.0],
        radii: [0.0; 4],
        color: [1.0, 0.0, 0.0, 1.0],
        color2: [0.0, 0.0, 1.0, 1.0],
        border_color: [0.0; 4],
        border_width: 0.0,
        fill: FillKind::RadialGradient,
        opacity: 1.0,
        shadow_blur: 0.0,
        blend: BlendMode::Normal,
    };
    r.render_primitives("#ffffff", &[radial], &[]).unwrap();
    let rgba = r.last_rgba().unwrap();
    let p = |x: usize, y: usize| -> [u8; 4] {
        let i = (y * 320 + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    let center = p(60, 60);
    let corner = p(22, 22);
    assert!(center[0] > 230 && center[2] < 30, "radial center {center:?}");
    assert!(corner[2] > 200 && corner[0] < 50, "radial corner {corner:?}");

    let mut blend_case = |bg: &str, color: [f32; 4], blend: BlendMode| -> [u8; 4] {
        let mut rect = PrimitiveRect::solid([0.0, 0.0, 40.0, 40.0], color);
        rect.blend = blend;
        let _ = r.render_primitives(bg, &[rect], &[]).unwrap();
        let rgba = r.last_rgba().unwrap();
        let i = (20 * 320 + 20) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    let mul = blend_case("#808080", [0.5, 0.5, 0.5, 1.0], BlendMode::Multiply);
    assert!((mul[0] as i32 - 64).abs() <= 2, "multiply {mul:?}");
    let scr = blend_case("#808080", [0.5, 0.5, 0.5, 1.0], BlendMode::Screen);
    assert!((scr[0] as i32 - 191).abs() <= 2, "screen {scr:?}");
    let ovl = blend_case("#c0c0c0", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::Overlay);
    assert!((ovl[0] as i32 - 161).abs() <= 3, "overlay {ovl:?}");
    let drk = blend_case("#808080", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::Darken);
    assert!((drk[0] as i32 - 64).abs() <= 2, "darken {drk:?}");
    let lgt = blend_case("#808080", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::Lighten);
    assert!((lgt[0] as i32 - 128).abs() <= 2, "lighten {lgt:?}");
    let plus = blend_case("#808080", [64.0 / 255.0, 64.0 / 255.0, 64.0 / 255.0, 1.0], BlendMode::PlusLighter);
    assert!((plus[0] as i32 - 192).abs() <= 2, "plus-lighter {plus:?}");

    // --- Colored triangle/path pipeline. ---
    let tris = [
        PathTriangle { a: [20.0, 20.0], b: [300.0, 20.0], c: [160.0, 220.0], color: [0.0, 1.0, 0.0, 1.0] },
        PathTriangle { a: [100.0, 100.0], b: [220.0, 100.0], c: [160.0, 160.0], color: [0.0, 0.0, 1.0, 1.0] },
    ];
    let pstats = r.render_path_triangles(&tris, "#ffffff").unwrap();
    assert!(pstats.primitives >= 2);
    let rgba = r.last_rgba().unwrap();
    let p = |x: usize, y: usize| -> [u8; 4] {
        let i = (y * 320 + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    assert_eq!(p(80, 60), [0, 255, 0, 255]);
    assert_eq!(p(160, 120), [0, 0, 255, 255]);
    assert_eq!(p(10, 230), [255, 255, 255, 255]);

    // --- Texture fit / tint / opacity via direct API. ---
    r.render_test_texture(tid, [20.0, 20.0, 120.0, 60.0], ImageFit::Contain, 1.0, [1.0; 4], "#ffffff")
        .unwrap();
    let rgba = r.last_rgba().unwrap();
    let p = |x: usize, y: usize| -> [u8; 4] {
        let i = (y * 320 + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    // Contain draws a centered 60x60 image inside the 120x60 box (x 50..110).
    assert_eq!(p(30, 50), [255, 255, 255, 255]);
    assert_eq!(p(60, 35), [255, 0, 0, 255]);
    assert_eq!(p(100, 65), [255, 255, 255, 255]);
    r.render_test_texture(tid, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 0.5, [1.0; 4], "#ffffff")
        .unwrap();
    let rgba = r.last_rgba().unwrap();
    let i = (40 * 320 + 40) * 4;
    let half = [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]];
    assert!(half[0] == 255 && (half[1] as i32 - 127).abs() <= 3, "opacity {half:?}");
    r.render_test_texture(tid, [20.0, 20.0, 80.0, 80.0], ImageFit::Fill, 1.0, [0.0, 0.0, 1.0, 1.0], "#ffffff")
        .unwrap();
    let rgba = r.last_rgba().unwrap();
    let i = (40 * 320 + 40) * 4;
    assert_eq!(&rgba[i..i + 4], &[0, 0, 0, 255], "tint blue on red");

    // --- Resize + recovery preserves texture payload and re-renders. ---
    r.resize(640, 480, 1.0).unwrap();
    assert_eq!(r.last_size(), Some((320, 240))); // updated on next render
    r.simulate_device_lost_for_test();
    assert_eq!(r.poll_status(), RendererStatus::DeviceLost);
    assert!(r.render(&dl, FrameInfo::default()).is_err());
    r.recover_device().unwrap();
    assert_eq!(r.poll_status(), RendererStatus::Ready);
    assert_eq!(r.recovery_count(), 1);
    let rst = r.render(&dl, FrameInfo { frame_index: 5, time_ms: 0.0 }).unwrap();
    assert_eq!(r.last_size(), Some((640, 480)));
    assert_eq!(rst.readback_bytes, 640 * 480 * 4);
    assert!(rst.textures_used >= 1);
    let rgba = r.last_rgba().unwrap();
    let i = (160 * 640 + 30) * 4;
    assert_eq!(&rgba[i..i + 4], &[255, 0, 0, 255], "texture preserved after recovery");

    // Destroy removes texture and URI mapping.
    r.destroy_resource(tid);
    assert_eq!(r.texture_count(), 0);
    assert!(r.update_texture(tid, &tex).is_err());
    assert!(r.render_test_texture(tid, [0.0, 0.0, 10.0, 10.0], ImageFit::Fill, 1.0, [1.0; 4], "#ffffff").is_err());

    // Invalid limits and lifecycle errors.
    assert!(r.resize(0, 100, 1.0).is_err());
    assert!(r.resize(100, 100, 0.0).is_err());
    assert!(r.create_texture(TextureDesc { width: 0, height: 10, label: "z".into() }).is_err());
    let big = TextureDesc { width: 100_000, height: 10, label: "big".into() };
    assert!(r.create_texture(big).is_err());
    let t2 = r.create_texture(TextureDesc { width: 2, height: 2, label: "t2".into() }).unwrap();
    assert!(r.update_texture(t2, &[0u8; 3]).is_err());
    assert!(r.update_texture(ResourceId(999_999), &[0u8; 16]).is_err());
    assert!(r.register_texture_uri(ResourceId(999_999), "x").is_err());
    r.shutdown();
    assert!(r.initialize(RendererConfig::default()).is_ok());
    assert!(r.initialize(RendererConfig::default()).is_err());

    let mut bad = WgpuRenderer::new().unwrap();
    assert!(matches!(
        bad.initialize(RendererConfig { width: 0, height: 10, ..Default::default() }),
        Err(webengine::renderer::RendererError::InvalidConfig(_))
    ));
    assert!(bad.render(&dl, FrameInfo::default()).is_err());
}

#[test]
fn wgpu_extended_filters_masks_and_shape_clips_pixels() {
    let probe = probe_info();
    if probe.fallback_reason.is_some() {
        eprintln!("SKIP extended wgpu filter/mask test: {}", probe.fallback_reason.unwrap());
        return;
    }
    let mut r = WgpuRenderer::new().expect("constructor");
    r.initialize(RendererConfig { width: 240, height: 200, ..Default::default() })
        .expect("initialize");

    let mut scene = Scene::empty(240.0);
    scene.height = 200.0;
    scene.background = "#ffffff".into();

    let mut hue = block_box(1, 10.0, 10.0, 40.0, 40.0, "#ff0000");
    hue.filter = Some("hue-rotate(120deg)".into());
    scene.boxes.push(hue);

    let mut mask = block_box(2, 60.0, 10.0, 80.0, 40.0, "#0000ff");
    mask.mask_image =
        Some("linear-gradient(to right, black 0%, transparent 50%, black 100%)".into());
    scene.boxes.push(mask);

    let mut poly = block_box(3, 10.0, 80.0, 100.0, 100.0, "#00ffff");
    poly.clip_path = Some("polygon(50% 0%, 100% 100%, 0% 100%)".into());
    scene.boxes.push(poly);

    let mut ellipse = block_box(4, 130.0, 80.0, 100.0, 60.0, "#ff00ff");
    ellipse.clip_path = Some("ellipse(50% 50% at 50% 50%)".into());
    scene.boxes.push(ellipse);

    let dl = DisplayList::from_scene(&scene);
    dl.validate().unwrap();
    r.render(&dl, FrameInfo { frame_index: 1, time_ms: 0.0 }).expect("render");
    let rgba = r.last_rgba().unwrap();
    let px = |x: usize, y: usize| {
        let i = (y * 240 + x) * 4;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    let hue_px = px(30, 30);
    assert!(
        hue_px[1] > hue_px[0] && hue_px[1] > hue_px[2] && hue_px[1] > 50,
        "hue-rotate {hue_px:?}"
    );
    let left = px(64, 30);
    assert!(left[2] > 230 && left[0] < 50, "mask left {left:?}");
    let mid = px(100, 30);
    assert!(mid[0] > 235 && mid[1] > 235 && mid[2] > 235, "mask mid {mid:?}");
    let right = px(138, 30);
    assert!(right[2] > 230 && right[0] < 50, "mask right {right:?}");
    assert_eq!(px(60, 160), [0, 255, 255, 255], "polygon inside");
    assert_eq!(px(20, 85), [255, 255, 255, 255], "polygon outside");
    assert_eq!(px(180, 110), [255, 0, 255, 255], "ellipse inside");
    assert_eq!(px(135, 85), [255, 255, 255, 255], "ellipse outside");
    r.shutdown();
}

#[test]
fn wgpu_invalid_display_list_and_caps_are_bounded() {
    let probe = probe_info();
    if probe.fallback_reason.is_some() {
        eprintln!("SKIP wgpu caps test: {}", probe.fallback_reason.unwrap());
        return;
    }
    let mut r = WgpuRenderer::new().unwrap();
    r.initialize(RendererConfig { width: 64, height: 64, ..Default::default() }).unwrap();
    let mut dl = DisplayList::empty(64.0, 64.0);
    dl.validate().unwrap();
    // Unbalanced PopLayer is rejected before GPU submission.
    dl.commands.push(webengine::display_list::PaintCommand::PopLayer { box_id: 1 });
    assert!(r.render(&dl, FrameInfo::default()).is_err());
    r.shutdown();
}

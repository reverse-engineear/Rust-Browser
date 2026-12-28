//! Phase 1/2 wgpu offscreen renderer probe.
//!
//! Build with: `cargo build --release --features wgpu --bin wgpu_probe`
//! Run:        `./target/release/wgpu_probe --width 320 --height 240 --frames 9`
//!
//! Proves real adapter/device creation, offscreen rendered pixels/readback,
//! Phase-2 graphics primitives (rounded bordered gradient cards, translucent
//! overlays, shadows, clip/rotate transforms, uploaded RGBA texture, colored
//! triangle/path input), optional integrated text/SVG-path/decoded-image scene
//! (`--scene integrated`), resize, device-loss recovery with resource
//! preservation and cleanup on the first available target platform (Linux
//! Vulkan/lavapipe software adapter in this workspace).

use std::path::PathBuf;
use std::time::Instant;

#[derive(Debug, Clone)]
struct Args {
    width: u32,
    height: u32,
    frames: usize,
    out: PathBuf,
    software: bool,
    json: bool,
    scene: String,
}

fn parse_args() -> Args {
    let mut a = Args {
        width: 320,
        height: 240,
        frames: 5,
        out: PathBuf::from("/tmp/opencode/wgpu_probe.ppm"),
        software: false,
        json: false,
        scene: "demo".into(),
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--width" => {
                if let Some(v) = it.next() {
                    if let Ok(n) = v.parse::<u32>() {
                        a.width = n.clamp(16, 4096);
                    }
                }
            }
            "--height" => {
                if let Some(v) = it.next() {
                    if let Ok(n) = v.parse::<u32>() {
                        a.height = n.clamp(16, 4096);
                    }
                }
            }
            "--frames" => {
                if let Some(v) = it.next() {
                    if let Ok(n) = v.parse::<usize>() {
                        a.frames = n.clamp(1, 120);
                    }
                }
            }
            "--out" => {
                if let Some(v) = it.next() {
                    a.out = PathBuf::from(v);
                }
            }
            "--scene" => {
                if let Some(v) = it.next() {
                    a.scene = v;
                }
            }
            "--software" => a.software = true,
            "--json" => a.json = true,
            "--help" | "-h" => {
                println!("Usage: wgpu_probe [--width N] [--height N] [--frames N] [--out file.ppm] [--scene demo|integrated] [--software] [--json]");
                std::process::exit(0);
            }
            _ => {}
        }
    }
    a
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn opt_bool(v: Option<bool>) -> &'static str {
    match v {
        Some(true) => "true",
        Some(false) => "false",
        None => "null",
    }
}

#[cfg(not(feature = "wgpu"))]
fn main() {
    eprintln!(
        "wgpu feature is not enabled in this build; rebuild with `cargo build --release --features wgpu --bin wgpu_probe`"
    );
    std::process::exit(2);
}

#[cfg(feature = "wgpu")]
fn main() {
    use webengine::display_list::DisplayList;
    use webengine::renderer::{FrameInfo, Renderer, RendererConfig, RendererStatus};
    use webengine::renderer_wgpu::{
        parse_css_color, probe_info, save_rgba_ppm, PathTriangle, WgpuRenderer,
    };
    use webengine::scene::{BoxKind, BoxMeta, Scene, SceneBox, SvgShape};

    let args = parse_args();
    if args.scene != "demo" && args.scene != "integrated" {
        eprintln!("unknown scene '{}'; supported scenes: demo, integrated", args.scene);
        std::process::exit(2);
    }
    if args.scene == "integrated" && (args.width < 640 || args.height < 480) {
        eprintln!("scene 'integrated' requires --width >= 640 and --height >= 480");
        std::process::exit(2);
    }
    let started = Instant::now();
    let probe = probe_info();
    if probe.fallback_reason.is_some() {
        eprintln!(
            "WGSL_WGPU_PROBE_UNAVAILABLE {}",
            probe.fallback_reason.unwrap_or_default()
        );
        std::process::exit(3);
    }
    let mut renderer = WgpuRenderer::new().expect("renderer constructor");
    let info = renderer
        .initialize(RendererConfig {
            width: args.width,
            height: args.height,
            scale_factor: 1.0,
            prefer_software_adapter: args.software,
            app_name: "rust_browser_wgpu_probe".into(),
        })
        .expect("wgpu initialize failed");
    let init_ms = started.elapsed().as_secs_f64() * 1000.0;

    // Upload a deterministic 4x4 RGBA8 test texture (2x2 color quadrants).
    let mut tex_rgba = Vec::with_capacity(4 * 4 * 4);
    for y in 0..4u32 {
        for x in 0..4u32 {
            let px = match (x < 2, y < 2) {
                (true, true) => [255, 0, 0, 255],    // top-left red
                (false, true) => [0, 255, 0, 255],   // top-right green
                (true, false) => [0, 0, 255, 255],   // bottom-left blue
                (false, false) => [255, 255, 255, 255], // bottom-right white
            };
            tex_rgba.extend_from_slice(&px);
        }
    }
    let tex_id = renderer
        .upload_rgba_texture(4, 4, &tex_rgba, "probe://rgba4x4")
        .expect("upload test texture");
    let _ = tex_id;

    // Deterministic 320x240 demo scene.
    let mut scene = Scene::empty(320.0);
    scene.height = 240.0;
    scene.background = "#ffffff".into();
    let make_block = |id: u32,
                      x: f32,
                      y: f32,
                      w: f32,
                      h: f32,
                      bg: Option<&str>,
                      gradient: Option<(&str, &str)>,
                      radius: f32,
                      border: Option<(&str, f32)>,
                      shadow: bool,
                      tf: [f32; 6],
                      clip: Option<[f32; 4]>,
                      blend: &str|
     -> SceneBox {
        let mut meta = BoxMeta::default();
        meta.clip = clip;
        SceneBox {
            id,
            dom_id: id,
            x,
            y,
            w,
            h,
            opacity: 1.0,
            tf,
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
            blend_mode: blend.into(),
            bg_blend_mode: String::new(),
            radius_corners: None,
            meta,
            kind: BoxKind::Block {
                bg: bg.map(|s| s.to_string()),
                gradient: gradient.map(|(a, b)| (a.to_string(), b.to_string())),
                radius,
                border: border.map(|(c, w)| (c.to_string(), w)),
                shadow,
            },
        }
    };
    let ident = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];
    let rot30: f32 = std::f32::consts::FRAC_PI_6;
    let tf_rot = [rot30.cos(), rot30.sin(), -rot30.sin(), rot30.cos(), 0.0, 0.0];
    // 1-2: solid red/blue blocks.
    scene.boxes.push(make_block(
        1, 20.0, 20.0, 70.0, 50.0, Some("#ff0000"), None, 0.0, None, false, ident, None, "",
    ));
    scene.boxes.push(make_block(
        2, 100.0, 20.0, 60.0, 50.0, Some("#0000ff"), None, 0.0, None, false, ident, None, "",
    ));
    // 3: shadowed rounded card.
    scene.boxes.push(make_block(
        3, 170.0, 20.0, 100.0, 60.0, Some("#ffcc00"), None, 8.0, None, true, ident, None, "",
    ));
    // 4: rounded bordered gradient card.
    scene.boxes.push(make_block(
        4, 20.0, 90.0, 130.0, 70.0, None, Some(("#ff0000", "#0000ff")), 12.0,
        Some(("#00ff00", 3.0)), false, ident, None, "",
    ));
    // 5: translucent overlay.
    scene.boxes.push(make_block(
        5, 155.0, 95.0, 70.0, 45.0, Some("rgba(255,0,0,0.5)"), None, 0.0, None, false,
        ident, None, "",
    ));
    // 6: clipped green block.
    scene.boxes.push(make_block(
        6, 20.0, 180.0, 150.0, 45.0, Some("#00cc00"), None, 0.0, None, false, ident,
        Some([40.0, 190.0, 90.0, 30.0]), "",
    ));
    // 7: rotated purple block.
    scene.boxes.push(make_block(
        7, 190.0, 180.0, 90.0, 40.0, Some("#9900ff"), None, 0.0, None, false, tf_rot, None, "",
    ));
    // 8: uploaded RGBA texture image box.
    let mut image_meta = BoxMeta::default();
    image_meta.object_fit = Some("fill".into());
    scene.boxes.push(SceneBox {
        id: 8,
        dom_id: 8,
        x: 235.0,
        y: 90.0,
        w: 60.0,
        h: 60.0,
        opacity: 1.0,
        tf: ident,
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
        meta: image_meta,
        kind: BoxKind::Image { src: "probe://rgba4x4".into(), alt: "probe texture".into() },
    });
    let mut fonts_loaded = 0usize;
    if args.scene == "integrated" {
        use image::ImageEncoder as _;
        scene.width = args.width as f32;
        scene.height = args.height as f32;
        // 1) Decoded PNG uploaded through image_cache -> image texture box.
        let mut png_rgba = Vec::new();
        for _ in 0..4 * 4 {
            png_rgba.extend_from_slice(&[0u8, 128, 255, 255]);
        }
        let mut png = Vec::new();
        image::codecs::png::PngEncoder::new(&mut png)
            .write_image(&png_rgba, 4, 4, image::ExtendedColorType::Rgba8)
            .expect("encode probe PNG");
        renderer
            .upload_encoded_image(&png, "probe://decoded.png")
            .expect("decode/upload probe PNG");
        let mut decoded_meta = BoxMeta::default();
        decoded_meta.object_fit = Some("fill".into());
        scene.boxes.push(SceneBox {
            id: 9,
            dom_id: 9,
            x: 30.0,
            y: 280.0,
            w: 120.0,
            h: 120.0,
            opacity: 1.0,
            tf: ident,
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
            meta: decoded_meta,
            kind: BoxKind::Image { src: "probe://decoded.png".into(), alt: "decoded PNG".into() },
        });

        // 2) Full SVG path tessellated by path_tessellator.
        scene.boxes.push(SceneBox {
            id: 10,
            dom_id: 10,
            x: 180.0,
            y: 280.0,
            w: 140.0,
            h: 140.0,
            opacity: 1.0,
            tf: ident,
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
            kind: BoxKind::Svg {
                view_box: (0.0, 0.0, 100.0, 100.0),
                shapes: vec![SvgShape::Path {
                    d: "M0 0 L100 0 L50 100 Z".into(),
                    fill: Some("#cc00cc".into()),
                    stroke: None,
                    stroke_width: 0.0,
                    tf: ident,
                }],
            },
        });

        // 3) Native text shaped/rasterized by text_engine + glyph atlas.
        fonts_loaded = renderer.load_system_fonts().expect("load system fonts");
        if fonts_loaded == 0 {
            eprintln!("WGPU_PROBE_TEXT_UNAVAILABLE no system font found for integrated scene");
            std::process::exit(3);
        }
        scene.boxes.push(SceneBox {
            id: 11,
            dom_id: 11,
            x: 360.0,
            y: 280.0,
            w: 240.0,
            h: 150.0,
            opacity: 1.0,
            tf: ident,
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
            kind: BoxKind::Text {
                text: "wgpu text\nRust 123".into(),
                font_size: 36.0,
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
        });
    }
    let display_list = DisplayList::from_scene(&scene);
    display_list.validate().expect("valid display list");

    let mut frame_us: Vec<f64> = Vec::new();
    let mut cpu_us: Vec<f64> = Vec::new();
    let mut render_us: Vec<f64> = Vec::new();
    let mut readback_us: Vec<f64> = Vec::new();
    let mut stats_json = String::new();
    let mut stats_summary = (0usize, 0usize, 0u64, 0usize);
    for i in 0..args.frames {
        let t = Instant::now();
        let stats = renderer
            .render(
                &display_list,
                FrameInfo {
                    frame_index: (i + 1) as u64,
                    time_ms: t.elapsed().as_secs_f64() * 1000.0,
                },
            )
            .expect("wgpu render failed");
        frame_us.push(t.elapsed().as_secs_f64() * 1_000_000.0);
        cpu_us.push(stats.cpu_prepare_us as f64);
        render_us.push(stats.render_us as f64);
        readback_us.push(stats.readback_us as f64);
        if i + 1 == args.frames {
            stats_json = stats.to_json();
            stats_summary = (
                stats.draw_calls,
                stats.primitives,
                stats.vertices,
                stats.textures_used,
            );
        }
    }
    let (w, h) = renderer.last_size().expect("frame size");
    let rgba = renderer.last_rgba().expect("frame readback").to_vec();
    assert_eq!(rgba.len(), (w * h * 4) as usize, "readback byte count");
    let px = |x: u32, y: u32| -> [u8; 4] {
        let i = ((y * w + x) * 4) as usize;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    };
    let _ = parse_css_color("#ffffff").unwrap();

    let mut failed: Vec<String> = Vec::new();
    if w >= 320 && h >= 240 {
        let exact: [(&str, [u8; 4], [u8; 4]); 10] = [
            ("background", px(2, 2), [255, 255, 255, 255]),
            ("red", px(40, 40), [255, 0, 0, 255]),
            ("blue", px(120, 40), [0, 0, 255, 255]),
            ("shadow_card", px(220, 50), [255, 204, 0, 255]),
            ("rounded_corner", px(22, 92), [255, 255, 255, 255]),
            ("gradient_border", px(21, 125), [0, 255, 0, 255]),
            ("clip_inside", px(80, 205), [0, 204, 0, 255]),
            ("clip_outside", px(30, 195), [255, 255, 255, 255]),
            ("rotated_center", px(235, 200), [153, 0, 255, 255]),
            ("rotated_outside", px(275, 182), [255, 255, 255, 255]),
        ];
        for (name, actual, expected) in exact {
            if actual != expected {
                failed.push(format!("{name}: got {actual:?}, expected {expected:?}"));
            }
        }
        let tex_checks: [(&str, [u8; 4], [u8; 4]); 4] = [
            ("texture_tl_red", px(250, 105), [255, 0, 0, 255]),
            ("texture_tr_green", px(280, 105), [0, 255, 0, 255]),
            ("texture_bl_blue", px(250, 135), [0, 0, 255, 255]),
            ("texture_br_white", px(280, 135), [255, 255, 255, 255]),
        ];
        for (name, actual, expected) in tex_checks {
            if actual != expected {
                failed.push(format!("{name}: got {actual:?}, expected {expected:?}"));
            }
        }
        // Gradient card: top is red-dominant, bottom blue-dominant.
        let gtop = px(85, 96);
        let gbot = px(85, 154);
        if !(gtop[0] > 170 && gtop[2] < 90) {
            failed.push(format!("gradient_top: got {gtop:?}"));
        }
        if !(gbot[2] > 170 && gbot[0] < 90) {
            failed.push(format!("gradient_bottom: got {gbot:?}"));
        }
        // Shadow: just outside bottom-right of the yellow card is darkened.
        let sh = px(273, 86);
        if !(sh[0] > 180 && sh[0] < 253 && sh[0] == sh[1] && sh[1] == sh[2]) {
            failed.push(format!("shadow_falloff: got {sh:?}"));
        }
        let far = px(312, 60);
        if far != [255, 255, 255, 255] {
            failed.push(format!("shadow_far: got {far:?}"));
        }
        // Translucent red 50% over white => (255, ~127, ~127).
        let over = px(190, 120);
        if !(over[0] == 255 && (over[1] as i32 - 127).abs() <= 3 && (over[2] as i32 - 127).abs() <= 3) {
            failed.push(format!("translucent_overlay: got {over:?}"));
        }
    } else {
        eprintln!("probe note: pixel demo checks require width>=320 and height>=240");
    }
    let mut image_decode_ok: Option<bool> = None;
    let mut svg_path_ok: Option<bool> = None;
    let mut text_ok: Option<bool> = None;
    if args.scene == "integrated" {
        let img_px = px(50, 300);
        let img_ok = img_px == [0, 128, 255, 255];
        if !img_ok {
            failed.push(format!("decoded_image_px: got {img_px:?}, expected [0, 128, 255, 255]"));
        }
        let svg_in = px(250, 330);
        let svg_out = px(190, 410);
        let svg_ok =
            svg_in == [204, 0, 204, 255] && svg_out == [255, 255, 255, 255];
        if !svg_ok {
            failed.push(format!(
                "svg_path_px: inside={svg_in:?}, outside={svg_out:?}"
            ));
        }
        let mut dark = 0usize;
        for y in 280..450u32 {
            for x in 360..600u32 {
                let p = px(x, y);
                if p[0] < 120 && p[1] < 140 && p[2] < 160 {
                    dark += 1;
                }
            }
        }
        let txt_ok = dark > 30;
        if !txt_ok {
            failed.push(format!("text_glyph_pixels: only {dark} dark pixels"));
        }
        image_decode_ok = Some(img_ok);
        svg_path_ok = Some(svg_ok);
        text_ok = Some(txt_ok);
    }
    if !failed.is_empty() {
        eprintln!("WGPU_PROBE_PIXEL_FAILURES {:?}", failed);
        std::process::exit(4);
    }
    let mut checksum: u64 = 1469598103934665603;
    for b in &rgba {
        checksum ^= *b as u64;
        checksum = checksum.wrapping_mul(1099511628211);
    }
    if let Some(parent) = args.out.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    save_rgba_ppm(&args.out, w, h, &rgba).expect("save ppm");

    // Colored triangle/path pipeline validation (public low-level API).
    let triangles = [
        PathTriangle { a: [20.0, 20.0], b: [300.0, 20.0], c: [160.0, 220.0], color: [0.0, 1.0, 0.0, 1.0] },
        PathTriangle { a: [100.0, 100.0], b: [220.0, 100.0], c: [160.0, 160.0], color: [0.0, 0.0, 1.0, 1.0] },
    ];
    let path_stats = renderer
        .render_path_triangles(&triangles, "#ffffff")
        .expect("render path triangles");
    let prgba = renderer.last_rgba().expect("path readback");
    let ppx = |x: usize, y: usize| -> [u8; 4] {
        let i = (y * w as usize + x) * 4;
        [prgba[i], prgba[i + 1], prgba[i + 2], prgba[i + 3]]
    };
    let mut path_ok = path_stats.primitives >= 2;
    if w >= 320 && h >= 240 {
        path_ok &= ppx(80, 60) == [0, 255, 0, 255];
        path_ok &= ppx(160, 120) == [0, 0, 255, 255];
        path_ok &= ppx(10, 230) == [255, 255, 255, 255];
    }
    if !path_ok {
        eprintln!("WGPU_PROBE_FAILED path triangle pixels");
        std::process::exit(4);
    }

    let present = renderer.present().expect("present offscreen");
    // Resize validation.
    let rw = (args.width * 2).min(16384);
    let rh = (args.height * 2).min(16384);
    renderer.resize(rw, rh, 1.0).expect("resize");
    let rstats = renderer
        .render(
            &display_list,
            FrameInfo {
                frame_index: (args.frames + 1) as u64,
                time_ms: 0.0,
            },
        )
        .expect("render after resize");
    let resized_size = renderer.last_size().unwrap_or((0, 0));
    let resized_ok = resized_size == (rw, rh) && rstats.readback_bytes == (rw * rh * 4) as usize;

    // Simulated device loss + recovery (texture resources preserved from CPU backups).
    renderer.simulate_device_lost_for_test();
    let lost_blocked = renderer
        .render(&display_list, FrameInfo::default())
        .is_err()
        && renderer.poll_status() == RendererStatus::DeviceLost;
    renderer.recover_device().expect("recover device");
    let recovered_stats = renderer
        .render(
            &display_list,
            FrameInfo {
                frame_index: (args.frames + 2) as u64,
                time_ms: 0.0,
            },
        )
        .expect("render after recovery");
    let mut texture_preserved_ok = recovered_stats.textures_used >= 1 && renderer.texture_count() >= 1;
    if rw >= 300 && rh >= 150 {
        let rrgba = renderer.last_rgba().expect("recovered readback");
        let tidx = ((105 * rw + 280) * 4) as usize;
        texture_preserved_ok &= rrgba[tidx..tidx + 4] == [0, 255, 0, 255];
    }
    let recovered_ok = renderer.poll_status() == RendererStatus::Ready
        && recovered_stats.readback_bytes == (rw * rh * 4) as usize
        && renderer.recovery_count() == 1;
    let integration_ok = [image_decode_ok, svg_path_ok, text_ok]
        .iter()
        .all(|v| v.unwrap_or(true));
    renderer.shutdown();
    let shutdown_ok = renderer.poll_status() == RendererStatus::ShuttingDown
        && renderer.render(&display_list, FrameInfo::default()).is_err();
    let all_ok = resized_ok
        && lost_blocked
        && recovered_ok
        && texture_preserved_ok
        && shutdown_ok
        && path_ok
        && integration_ok;

    frame_us.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    cpu_us.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    render_us.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    readback_us.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let median = |v: &[f64]| percentile(v, 0.5);
    let p95 = |v: &[f64]| percentile(v, 0.95);
    let total_ms = started.elapsed().as_secs_f64() * 1000.0;
    if args.json {
        println!(
            "{{\"ok\":{},\"scene\":\"{}\",\"adapter\":\"{}\",\"backend\":\"{}\",\"deviceType\":\"{}\",\"driver\":\"{}\",\"maxTextureDimension\":{},\"width\":{},\"height\":{},\"frames\":{},\"initMs\":{:.3},\"frameMedianUs\":{:.2},\"frameP95Us\":{:.2},\"cpuMedianUs\":{:.2},\"renderMedianUs\":{:.2},\"readbackMedianUs\":{:.2},\"checksum\":\"{:016x}\",\"ppm\":\"{}\",\"drawCalls\":{},\"primitives\":{},\"vertices\":{},\"texturesUsed\":{},\"fontsLoaded\":{},\"imageDecodeOk\":{},\"svgPathOk\":{},\"textOk\":{},\"pathCheckOk\":{},\"resizedOk\":{},\"lostBlocked\":{},\"recoveredOk\":{},\"texturePreservedOk\":{},\"shutdownOk\":{},\"totalMs\":{:.2},\"stats\":{}}}",
            all_ok,
            args.scene,
            info.adapter_name,
            info.backend,
            info.device_type,
            renderer.adapter_description(),
            info.capabilities.max_texture_dimension,
            w,
            h,
            args.frames,
            init_ms,
            median(&frame_us),
            p95(&frame_us),
            median(&cpu_us),
            median(&render_us),
            median(&readback_us),
            checksum,
            args.out.display(),
            stats_summary.0,
            stats_summary.1,
            stats_summary.2,
            stats_summary.3,
            fonts_loaded,
            opt_bool(image_decode_ok),
            opt_bool(svg_path_ok),
            opt_bool(text_ok),
            path_ok,
            resized_ok,
            lost_blocked,
            recovered_ok,
            texture_preserved_ok,
            shutdown_ok,
            total_ms,
            stats_json
        );
    } else {
        println!("scene: {}", args.scene);
        println!("adapter: {}", renderer.adapter_description());
        println!("backend: {} deviceType: {} maxTextureDimension={}", info.backend, info.device_type, info.capabilities.max_texture_dimension);
        println!("init: {:.3} ms; frames: {}", init_ms, args.frames);
        println!("frame: median {:.2} us p95 {:.2} us", median(&frame_us), p95(&frame_us));
        println!("cpu_prepare: median {:.2} us; render: median {:.2} us; readback: median {:.2} us", median(&cpu_us), median(&render_us), median(&readback_us));
        println!("stats: drawCalls={} primitives={} vertices={} texturesUsed={} fontsLoaded={}", stats_summary.0, stats_summary.1, stats_summary.2, stats_summary.3, fonts_loaded);
        println!("pixels: ok (solid/rounded-border-gradient/shadow/overlay/clip/rotate/texture) checksum={checksum:016x}");
        println!("integration: imageDecode={} svgPath={} text={}", opt_bool(image_decode_ok), opt_bool(svg_path_ok), opt_bool(text_ok));
        println!("path_triangles: ok={path_ok}");
        println!("output: {}{}", args.out.display(), if present.presented { " (offscreen readback)" } else { "" });
        println!("resize: {resized_ok} -> {rw}x{rh}; device_loss_blocked: {lost_blocked}; recovered: {recovered_ok}; texture_preserved: {texture_preserved_ok}; shutdown: {shutdown_ok}");
        println!("total: {:.2} ms", total_ms);
    }
    if !all_ok {
        eprintln!("WGSL_WGPU_PROBE_FAILED stage validation");
        std::process::exit(5);
    }
    println!("WGSL_WGPU_PROBE_OK");
}

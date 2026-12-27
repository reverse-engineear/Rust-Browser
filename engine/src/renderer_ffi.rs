//! Additive C ABI for renderer selection/probing.
//!
//! Kept separate from `ffi.rs` so the existing browser engine ABI remains
//! untouched during Phase 1 migration. All strings returned to Dart use the
//! same CString allocation/free convention as `engine_scene_json` and can be
//! released with `engine_string_free`.

use crate::renderer::{
    create_renderer_with_fallback, requested_renderer_info, RendererConfig, RendererKind,
};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::{OnceLock, RwLock};

#[derive(Debug, Clone)]
struct RendererRuntimeState {
    selected: RendererKind,
    last_requested: RendererKind,
    fallback_reason: Option<String>,
    renderer_available: bool,
}

fn runtime_state() -> &'static RwLock<RendererRuntimeState> {
    static STATE: OnceLock<RwLock<RendererRuntimeState>> = OnceLock::new();
    STATE.get_or_init(|| {
        RwLock::new(RendererRuntimeState {
            selected: RendererKind::FlutterScene,
            last_requested: RendererKind::FlutterScene,
            fallback_reason: None,
            renderer_available: true,
        })
    })
}

fn to_c_string(s: String) -> *mut c_char {
    let mut bytes: Vec<u8> = s.into_bytes();
    bytes.retain(|&b| b != 0);
    CString::new(bytes).map(|c| c.into_raw()).unwrap_or(ptr::null_mut())
}

fn wgpu_feature_enabled() -> bool {
    cfg!(feature = "wgpu")
}

fn backend_available(kind: RendererKind) -> bool {
    match kind {
        RendererKind::FlutterScene => true,
        RendererKind::Wgpu => {
            if !wgpu_feature_enabled() {
                return false;
            }
            #[cfg(feature = "wgpu")]
            {
                crate::renderer_wgpu::probe_info().initialized
                    || crate::renderer_wgpu::probe_info().fallback_reason.is_none()
            }
            #[cfg(not(feature = "wgpu"))]
            {
                false
            }
        }
    }
}

fn runtime_info_json() -> String {
    let state = runtime_state().read().unwrap().clone();
    let selected_info = requested_renderer_info(state.selected);
    let flutter_info = requested_renderer_info(RendererKind::FlutterScene);
    let wgpu_info = requested_renderer_info(RendererKind::Wgpu);
    let cancel = match &state.fallback_reason {
        Some(r) => format!("\"{}\"", crate::json::escape(r)),
        None => "null".into(),
    };
    format!(
        "{{\"selected\":\"{}\",\"lastRequested\":\"{}\",\"fallbackReason\":{},\"wgpuFeatureEnabled\":{},\"availableBackends\":[\"flutter\"{}],\"flutter\":{},\"wgpu\":{},\"selectedInfo\":{},\"wgpuPrototypeOnly\":true}}",
        state.selected.as_str(),
        state.last_requested.as_str(),
        cancel,
        wgpu_feature_enabled(),
        if backend_available(RendererKind::Wgpu) {
            ",\"wgpu\""
        } else {
            ""
        },
        flutter_info.to_json(),
        wgpu_info.to_json(),
        selected_info.to_json(),
    )
}

/// Returns renderer capability/selection JSON without touching the engine.
#[no_mangle]
pub extern "C" fn engine_renderer_info_json() -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(runtime_info_json)) {
        Ok(json) => to_c_string(json),
        Err(_) => to_c_string(
            "{\"selected\":\"flutter\",\"error\":\"renderer info panic\"}".to_string(),
        ),
    }
}

/// Probes the wgpu backend (adapter/device/readback availability) with the
/// configured feature flags. This does not render pixels; the prototype binary
/// and integration tests exercise actual rendering.
#[no_mangle]
pub extern "C" fn engine_renderer_probe_wgpu_json() -> *mut c_char {
    let json = catch_unwind(AssertUnwindSafe(|| {
        let mut info = requested_renderer_info(RendererKind::Wgpu);
        info.initialized = false;
        format!(
            "{{\"featureEnabled\":{},\"available\":{},\"info\":{}}}",
            wgpu_feature_enabled(),
            backend_available(RendererKind::Wgpu),
            info.to_json()
        )
    }))
    .unwrap_or_else(|_| {
        "{\"featureEnabled\":false,\"available\":false,\"error\":\"probe panic\"}".to_string()
    });
    to_c_string(json)
}

/// Selects the preferred renderer kind: `flutter`, `flutterscene`, `wgpu`,
/// `wgpu-offscreen`, or `auto`. Returns 0 when the requested backend is
/// available/selected, -2 when unavailable (selection remains Flutter and the
/// fallback reason is recorded), -1 for invalid input, -3 on internal panic.
#[no_mangle]
pub extern "C" fn engine_renderer_select(kind: *const c_char) -> i32 {
    if kind.is_null() {
        return -1;
    }
    let value = match unsafe { CStr::from_ptr(kind) }.to_str() {
        Ok(v) => v.trim().to_string(),
        Err(_) => return -1,
    };
    let result = catch_unwind(AssertUnwindSafe(|| {
        let parsed = if value.eq_ignore_ascii_case("auto") {
            Some(RendererKind::FlutterScene)
        } else {
            RendererKind::parse(&value)
        };
        let Some(requested) = parsed else {
            return -1;
        };
        let mut state = runtime_state().write().unwrap();
        state.last_requested = requested;
        if requested == RendererKind::Wgpu {
            if !backend_available(RendererKind::Wgpu) {
                state.selected = RendererKind::FlutterScene;
                let info = requested_renderer_info(RendererKind::Wgpu);
                state.fallback_reason = Some(
                    info.fallback_reason
                        .unwrap_or_else(|| "wgpu backend unavailable; using Flutter renderer".into()),
                );
                return -2;
            }
        }
        state.selected = requested;
        state.fallback_reason = None;
        0
    }));
    match result {
        Ok(code) => code,
        Err(_) => -3,
    }
}

/// Resets runtime renderer selection to the safe default (Flutter renderer).
#[no_mangle]
pub extern "C" fn engine_renderer_reset() -> i32 {
    match runtime_state().write() {
        Ok(mut state) => {
            state.selected = RendererKind::FlutterScene;
            state.last_requested = RendererKind::FlutterScene;
            state.fallback_reason = None;
            0
        }
        Err(_) => -1,
    }
}

/// Initializes a renderer through the common lifecycle with fallback and
/// returns a JSON summary (used by tests/tools; does not retain the renderer).
#[no_mangle]
pub extern "C" fn engine_renderer_smoke_json(width: u32, height: u32) -> *mut c_char {
    let json = catch_unwind(AssertUnwindSafe(|| {
        let config = RendererConfig {
            width: width.clamp(1, 16384),
            height: height.clamp(1, 16384),
            ..RendererConfig::default()
        };
        let state = runtime_state().read().unwrap().clone();
        let (mut renderer, info, fallback) =
            create_renderer_with_fallback(state.selected, config);
        let list = crate::display_list::DisplayList::empty(390.0, 844.0);
        let stats = renderer
            .render(
                &list,
                crate::renderer::FrameInfo {
                    frame_index: 1,
                    time_ms: 0.0,
                },
            )
            .map(|s| s.to_json())
            .unwrap_or_else(|e| format!("{{\"error\":\"{}\"}}", crate::json::escape(&e.to_string())));
        let present = renderer
            .present()
            .map(|p| p.presented)
            .unwrap_or(false);
        renderer.shutdown();
        let fb = match fallback {
            Some(r) => format!("\"{}\"", crate::json::escape(&r)),
            None => "null".into(),
        };
        format!(
            "{{\"info\":{},\"fallback\":{},\"stats\":{},\"presented\":{}}}",
            info.to_json(),
            fb,
            stats,
            present
        )
    }))
    .unwrap_or_else(|_| "{\"error\":\"renderer smoke panic\"}".to_string());
    to_c_string(json)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn take(ptr: *mut c_char) -> String {
        if ptr.is_null() {
            return String::new();
        }
        let s = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        unsafe {
            drop(CString::from_raw(ptr));
        }
        s
    }

    #[test]
    fn info_and_selection_contract_are_honest() {
        engine_renderer_reset();
        let info = take(engine_renderer_info_json());
        assert!(info.contains("\"selected\":\"flutter\""));
        assert!(info.contains("\"availableBackends\":[\"flutter\""));
        assert!(info.contains("\"wgpuPrototypeOnly\":true"));

        let wgpu = CString::new("wgpu").unwrap();
        let rc = engine_renderer_select(wgpu.as_ptr());
        if !cfg!(feature = "wgpu") {
            assert_eq!(rc, -2);
            let info = take(engine_renderer_info_json());
            assert!(info.contains("\"selected\":\"flutter\""));
            assert!(info.contains("\"fallbackReason\":\""));
        }
        let bad = CString::new("not-a-renderer").unwrap();
        assert_eq!(engine_renderer_select(bad.as_ptr()), -1);
        assert_eq!(engine_renderer_select(ptr::null()), -1);

        let flutter = CString::new("flutter").unwrap();
        assert_eq!(engine_renderer_select(flutter.as_ptr()), 0);
        engine_renderer_reset();
    }

    #[test]
    fn smoke_lifecycle_returns_stats_or_honest_error() {
        engine_renderer_reset();
        let json = take(engine_renderer_smoke_json(320, 240));
        assert!(json.contains("\"info\":"));
        assert!(json.contains("\"presented\":true"));
        assert!(json.contains("\"fallback\":null"));
    }
}

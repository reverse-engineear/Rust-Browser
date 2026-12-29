use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use crate::frame::Frame;
use crate::player::{MediaEngine, PlayerConfig, PlayerError, State};

pub const WATERFOX_CUSTOM_PLAYER_ABI_VERSION: u32 = 1;

pub const WATERFOX_CUSTOM_PLAYER_OK: i32 = 0;
pub const WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT: i32 = -1;
pub const WATERFOX_CUSTOM_PLAYER_ERR_INVALID_STATE: i32 = -2;
pub const WATERFOX_CUSTOM_PLAYER_ERR_CLOSED: i32 = -3;
pub const WATERFOX_CUSTOM_PLAYER_ERR_NO_SOURCE: i32 = -4;
pub const WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED: i32 = -5;
pub const WATERFOX_CUSTOM_PLAYER_ERR_DECODER_FAILED: i32 = -6;
pub const WATERFOX_CUSTOM_PLAYER_ERR_FRAME_HELD: i32 = -7;
pub const WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL: i32 = -8;

pub const WATERFOX_CUSTOM_PLAYER_STATE_EMPTY: i32 = 0;
pub const WATERFOX_CUSTOM_PLAYER_STATE_LOADING: i32 = 1;
pub const WATERFOX_CUSTOM_PLAYER_STATE_READY: i32 = 2;
pub const WATERFOX_CUSTOM_PLAYER_STATE_PLAYING: i32 = 3;
pub const WATERFOX_CUSTOM_PLAYER_STATE_PAUSED: i32 = 4;
pub const WATERFOX_CUSTOM_PLAYER_STATE_ENDED: i32 = 5;
pub const WATERFOX_CUSTOM_PLAYER_STATE_STOPPED: i32 = 6;
pub const WATERFOX_CUSTOM_PLAYER_STATE_CLOSED: i32 = 7;
pub const WATERFOX_CUSTOM_PLAYER_STATE_ERROR: i32 = 8;

const MAX_RING_CAPACITY: usize = 4096;
const EMPTY_CSTR: &[u8] = b"\0";
const NULL_HANDLE_ERROR: &[u8] = b"invalid player handle\0";

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WaterfoxCustomFrameInfo {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub serial: u64,
    pub pts_ms: f64,
    pub duration_ms: f64,
    pub data: *const u8,
    pub data_len: usize,
}

impl WaterfoxCustomFrameInfo {
    fn empty() -> Self {
        WaterfoxCustomFrameInfo {
            width: 0,
            height: 0,
            stride: 0,
            serial: 0,
            pts_ms: 0.0,
            duration_ms: 0.0,
            data: ptr::null(),
            data_len: 0,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct WaterfoxCustomPlayerConfig {
    pub ffmpeg_bin: *const c_char,
    pub ring_capacity: u32,
    pub max_width: u32,
    pub max_height: u32,
}

struct FfiState {
    delivered_serial: u64,
    min_generation: u64,
    current: Option<Frame>,
    last_error: Option<CString>,
}

pub struct WaterfoxCustomPlayer {
    player: MediaEngine,
    state: Mutex<FfiState>,
}

impl WaterfoxCustomPlayer {
    fn lock(&self) -> MutexGuard<'_, FfiState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn clear_error(&self) {
        self.lock().last_error = None;
    }

    fn record_error(&self, message: impl AsRef<str>) {
        self.lock().last_error = Some(cstring_lossy(message.as_ref()));
    }
}

fn cstring_lossy(text: &str) -> CString {
    let bytes: Vec<u8> = text
        .as_bytes()
        .iter()
        .map(|&byte| if byte == 0 { b'?' } else { byte })
        .collect();
    CString::new(bytes).unwrap_or_default()
}

fn status_for_error(error: &PlayerError) -> i32 {
    match error {
        PlayerError::InvalidState { .. } => WATERFOX_CUSTOM_PLAYER_ERR_INVALID_STATE,
        PlayerError::Closed => WATERFOX_CUSTOM_PLAYER_ERR_CLOSED,
        PlayerError::LoadFailed(_) => WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED,
        PlayerError::NoSource => WATERFOX_CUSTOM_PLAYER_ERR_NO_SOURCE,
        PlayerError::InvalidArgument(_) => WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT,
        PlayerError::DecoderFailed(_) => WATERFOX_CUSTOM_PLAYER_ERR_DECODER_FAILED,
    }
}

fn state_code(state: State) -> i32 {
    match state {
        State::Empty => WATERFOX_CUSTOM_PLAYER_STATE_EMPTY,
        State::Loading => WATERFOX_CUSTOM_PLAYER_STATE_LOADING,
        State::Ready => WATERFOX_CUSTOM_PLAYER_STATE_READY,
        State::Playing => WATERFOX_CUSTOM_PLAYER_STATE_PLAYING,
        State::Paused => WATERFOX_CUSTOM_PLAYER_STATE_PAUSED,
        State::Ended => WATERFOX_CUSTOM_PLAYER_STATE_ENDED,
        State::Stopped => WATERFOX_CUSTOM_PLAYER_STATE_STOPPED,
        State::Closed => WATERFOX_CUSTOM_PLAYER_STATE_CLOSED,
        State::Error => WATERFOX_CUSTOM_PLAYER_STATE_ERROR,
    }
}

fn finish_operation(handle: &WaterfoxCustomPlayer, result: Result<(), PlayerError>) -> i32 {
    match result {
        Ok(()) => {
            handle.clear_error();
            WATERFOX_CUSTOM_PLAYER_OK
        }
        Err(error) => {
            let status = status_for_error(&error);
            handle.record_error(error.to_string());
            status
        }
    }
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_abi_version() -> u32 {
    WATERFOX_CUSTOM_PLAYER_ABI_VERSION
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_create(
    config: *const WaterfoxCustomPlayerConfig,
) -> *mut WaterfoxCustomPlayer {
    catch_unwind(AssertUnwindSafe(|| {
        let mut player_config = PlayerConfig::new();
        if !config.is_null() {
            let config = unsafe { &*config };
            if !config.ffmpeg_bin.is_null() {
                let binary = unsafe { CStr::from_ptr(config.ffmpeg_bin) };
                let Ok(binary) = binary.to_str() else {
                    return ptr::null_mut();
                };
                if !binary.is_empty() {
                    player_config.ffmpeg_bin = PathBuf::from(binary);
                }
            }
            let ring_capacity = if config.ring_capacity == 0 {
                player_config.ring_capacity
            } else {
                (config.ring_capacity as usize).clamp(1, MAX_RING_CAPACITY)
            };
            player_config = player_config.with_ring_capacity(ring_capacity);
            if config.max_width > 0 {
                player_config.max_width = Some(config.max_width);
            }
            if config.max_height > 0 {
                player_config.max_height = Some(config.max_height);
            }
        }
        let player = MediaEngine::new(player_config);
        Box::into_raw(Box::new(WaterfoxCustomPlayer {
            player,
            state: Mutex::new(FfiState {
                delivered_serial: 0,
                min_generation: 0,
                current: None,
                last_error: None,
            }),
        }))
    }))
    .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_destroy(player: *mut WaterfoxCustomPlayer) {
    if player.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        drop(Box::from_raw(player));
    }));
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_load(
    player: *mut WaterfoxCustomPlayer,
    source: *const c_char,
    extra_args: *const c_char,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        if source.is_null() {
            handle.record_error("source must not be null");
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let source = unsafe { CStr::from_ptr(source) };
        let Ok(source) = source.to_str() else {
            handle.record_error("source is not valid UTF-8");
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        };
        let extra_args = if extra_args.is_null() {
            ""
        } else {
            let extra_args = unsafe { CStr::from_ptr(extra_args) };
            let Ok(extra_args) = extra_args.to_str() else {
                handle.record_error("extra_args is not valid UTF-8");
                return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
            };
            extra_args
        };
        match handle.player.load_with_extra_args(source, extra_args) {
            Ok(_) => {
                handle.lock().min_generation = handle.player.generation();
                handle.clear_error();
                WATERFOX_CUSTOM_PLAYER_OK
            }
            Err(error) => {
                let status = status_for_error(&error);
                handle.record_error(error.to_string());
                status
            }
        }
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_play(player: *mut WaterfoxCustomPlayer) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        finish_operation(handle, handle.player.play())
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_pause(player: *mut WaterfoxCustomPlayer) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        finish_operation(handle, handle.player.pause())
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_stop(player: *mut WaterfoxCustomPlayer) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        finish_operation(handle, handle.player.stop())
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_seek(
    player: *mut WaterfoxCustomPlayer,
    position_ms: f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        let result = finish_operation(handle, handle.player.seek(position_ms));
        if result == WATERFOX_CUSTOM_PLAYER_OK {
            handle.lock().min_generation = handle.player.generation();
        }
        result
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_set_rate(
    player: *mut WaterfoxCustomPlayer,
    rate: f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        finish_operation(handle, handle.player.set_rate(rate))
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_set_volume(
    player: *mut WaterfoxCustomPlayer,
    volume: f64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        finish_operation(handle, handle.player.set_volume(volume))
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_close(player: *mut WaterfoxCustomPlayer) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        handle.player.close();
        handle.clear_error();
        WATERFOX_CUSTOM_PLAYER_OK
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_acquire_frame(
    player: *mut WaterfoxCustomPlayer,
    out: *mut WaterfoxCustomFrameInfo,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        unsafe {
            ptr::write(out, WaterfoxCustomFrameInfo::empty());
        }
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        let mut inner = handle.lock();
        if inner.current.is_some() {
            inner.last_error =
                Some(cstring_lossy("a frame is already acquired; call release_frame first"));
            return WATERFOX_CUSTOM_PLAYER_ERR_FRAME_HELD;
        }
        if handle.player.state() == State::Closed {
            inner.last_error = Some(cstring_lossy("player is closed"));
            return WATERFOX_CUSTOM_PLAYER_ERR_CLOSED;
        }
        let Some(frame) =
            handle
                .player
                .wait_for_frame(inner.delivered_serial, Duration::ZERO)
        else {
            return 0;
        };
        if frame.generation() < inner.min_generation {
            return 0;
        }
        let info = frame.info().clone();
        let Ok(stride) = u32::try_from(info.stride) else {
            inner.last_error = Some(cstring_lossy("frame stride exceeds 32-bit range"));
            return WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL;
        };
        let data = frame.data();
        let out_info = WaterfoxCustomFrameInfo {
            width: info.width,
            height: info.height,
            stride,
            serial: info.serial,
            pts_ms: info.pts_ms,
            duration_ms: info.duration_ms,
            data: data.as_ptr(),
            data_len: data.len(),
        };
        inner.delivered_serial = info.serial;
        inner.current = Some(frame);
        drop(inner);
        unsafe {
            ptr::write(out, out_info);
        }
        1
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_release_frame(player: *mut WaterfoxCustomPlayer) {
    if player.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*player };
        handle.lock().current = None;
    }));
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_state(player: *mut WaterfoxCustomPlayer) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT;
        }
        let handle = unsafe { &*player };
        state_code(handle.player.state())
    }))
    .unwrap_or(WATERFOX_CUSTOM_PLAYER_ERR_INTERNAL)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_state_name(state: i32) -> *const c_char {
    match state {
        WATERFOX_CUSTOM_PLAYER_STATE_EMPTY => b"empty\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_LOADING => b"loading\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_READY => b"ready\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_PLAYING => b"playing\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_PAUSED => b"paused\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_ENDED => b"ended\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_STOPPED => b"stopped\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_CLOSED => b"closed\0".as_ptr() as *const c_char,
        WATERFOX_CUSTOM_PLAYER_STATE_ERROR => b"error\0".as_ptr() as *const c_char,
        _ => b"unknown\0".as_ptr() as *const c_char,
    }
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_position_ms(player: *mut WaterfoxCustomPlayer) -> f64 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return 0.0;
        }
        let handle = unsafe { &*player };
        handle.player.position_ms()
    }))
    .unwrap_or(0.0)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_duration_ms(player: *mut WaterfoxCustomPlayer) -> f64 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return 0.0;
        }
        let handle = unsafe { &*player };
        handle.player.duration_ms()
    }))
    .unwrap_or(0.0)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_rate(player: *mut WaterfoxCustomPlayer) -> f64 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return 0.0;
        }
        let handle = unsafe { &*player };
        handle.player.rate()
    }))
    .unwrap_or(0.0)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_volume(player: *mut WaterfoxCustomPlayer) -> f64 {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return 0.0;
        }
        let handle = unsafe { &*player };
        handle.player.volume()
    }))
    .unwrap_or(0.0)
}

#[no_mangle]
pub extern "C" fn waterfox_custom_player_last_error(
    player: *mut WaterfoxCustomPlayer,
) -> *const c_char {
    catch_unwind(AssertUnwindSafe(|| {
        if player.is_null() {
            return NULL_HANDLE_ERROR.as_ptr() as *const c_char;
        }
        let handle = unsafe { &*player };
        let mut inner = handle.lock();
        if inner.last_error.is_none() {
            if let Some(message) = handle.player.last_error() {
                inner.last_error = Some(cstring_lossy(&message));
            }
        }
        match &inner.last_error {
            Some(message) => message.as_ptr(),
            None => EMPTY_CSTR.as_ptr() as *const c_char,
        }
    }))
    .unwrap_or(NULL_HANDLE_ERROR.as_ptr() as *const c_char)
}

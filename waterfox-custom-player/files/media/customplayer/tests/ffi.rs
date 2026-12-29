use std::env;
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::ptr;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use waterfox_custom_player::ffi::{
    waterfox_custom_player_abi_version, waterfox_custom_player_acquire_frame,
    waterfox_custom_player_close, waterfox_custom_player_create,
    waterfox_custom_player_destroy, waterfox_custom_player_duration_ms,
    waterfox_custom_player_last_error, waterfox_custom_player_load,
    waterfox_custom_player_pause, waterfox_custom_player_play,
    waterfox_custom_player_position_ms, waterfox_custom_player_rate,
    waterfox_custom_player_release_frame, waterfox_custom_player_seek,
    waterfox_custom_player_set_rate, waterfox_custom_player_set_volume,
    waterfox_custom_player_state, waterfox_custom_player_state_name,
    waterfox_custom_player_stop, waterfox_custom_player_volume,
    WaterfoxCustomFrameInfo, WaterfoxCustomPlayer, WaterfoxCustomPlayerConfig, WATERFOX_CUSTOM_PLAYER_ABI_VERSION,
    WATERFOX_CUSTOM_PLAYER_ERR_CLOSED, WATERFOX_CUSTOM_PLAYER_ERR_FRAME_HELD,
    WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT, WATERFOX_CUSTOM_PLAYER_ERR_INVALID_STATE,
    WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED, WATERFOX_CUSTOM_PLAYER_OK,
    WATERFOX_CUSTOM_PLAYER_STATE_CLOSED, WATERFOX_CUSTOM_PLAYER_STATE_EMPTY,
    WATERFOX_CUSTOM_PLAYER_STATE_ERROR, WATERFOX_CUSTOM_PLAYER_STATE_PAUSED,
    WATERFOX_CUSTOM_PLAYER_STATE_PLAYING, WATERFOX_CUSTOM_PLAYER_STATE_READY,
    WATERFOX_CUSTOM_PLAYER_STATE_STOPPED,
};

const HEADER: &str = include_str!("../include/waterfox_custom_player.h");

fn create_default() -> *mut WaterfoxCustomPlayer {
    let player = waterfox_custom_player_create(ptr::null());
    assert!(!player.is_null());
    player
}

fn c_string(ptr: *const c_char) -> String {
    assert!(!ptr.is_null());
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

fn empty_info() -> WaterfoxCustomFrameInfo {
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

#[test]
fn abi_version_and_header_are_in_sync() {
    assert_eq!(waterfox_custom_player_abi_version(), WATERFOX_CUSTOM_PLAYER_ABI_VERSION);
    assert_eq!(WATERFOX_CUSTOM_PLAYER_ABI_VERSION, 1);
    assert!(HEADER.contains("#define WATERFOX_CUSTOM_PLAYER_ABI_VERSION 1u"));
    assert!(HEADER.contains("extern \"C\""));
    assert!(HEADER.contains("typedef struct WaterfoxCustomFrameInfo"));
    assert_eq!(c_string(waterfox_custom_player_state_name(WATERFOX_CUSTOM_PLAYER_STATE_EMPTY)), "empty");
    assert_eq!(c_string(waterfox_custom_player_state_name(WATERFOX_CUSTOM_PLAYER_STATE_READY)), "ready");
    assert_eq!(c_string(waterfox_custom_player_state_name(WATERFOX_CUSTOM_PLAYER_STATE_ERROR)), "error");
    assert_eq!(c_string(waterfox_custom_player_state_name(-99)), "unknown");
}

#[test]
fn create_destroy_and_null_checks() {
    waterfox_custom_player_destroy(ptr::null_mut());
    waterfox_custom_player_release_frame(ptr::null_mut());

    assert_eq!(waterfox_custom_player_play(ptr::null_mut()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_pause(ptr::null_mut()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_stop(ptr::null_mut()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_seek(ptr::null_mut(), 0.0), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_set_rate(ptr::null_mut(), 1.0), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_set_volume(ptr::null_mut(), 1.0), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_close(ptr::null_mut()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_load(ptr::null_mut(), ptr::null(), ptr::null()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(
        waterfox_custom_player_acquire_frame(ptr::null_mut(), ptr::null_mut()),
        WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT
    );
    assert_eq!(waterfox_custom_player_state(ptr::null_mut()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_position_ms(ptr::null_mut()), 0.0);
    assert_eq!(waterfox_custom_player_duration_ms(ptr::null_mut()), 0.0);
    assert_eq!(waterfox_custom_player_rate(ptr::null_mut()), 0.0);
    assert_eq!(waterfox_custom_player_volume(ptr::null_mut()), 0.0);
    assert_eq!(c_string(waterfox_custom_player_last_error(ptr::null_mut())), "invalid player handle");

    let player = create_default();
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_EMPTY);
    assert_eq!(c_string(waterfox_custom_player_state_name(waterfox_custom_player_state(player))), "empty");
    assert_eq!(waterfox_custom_player_position_ms(player), 0.0);
    assert_eq!(waterfox_custom_player_duration_ms(player), 0.0);
    assert_eq!(waterfox_custom_player_rate(player), 1.0);
    assert_eq!(waterfox_custom_player_volume(player), 1.0);
    assert_eq!(c_string(waterfox_custom_player_last_error(player)), "");

    assert_eq!(waterfox_custom_player_acquire_frame(player, ptr::null_mut()), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    let mut info = empty_info();
    info.serial = 99;
    info.data_len = 123;
    assert_eq!(waterfox_custom_player_acquire_frame(player, &mut info), 0);
    assert_eq!(info.serial, 0);
    assert_eq!(info.data_len, 0);
    assert!(info.data.is_null());

    assert_eq!(waterfox_custom_player_play(player), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_STATE);
    let first_error = waterfox_custom_player_last_error(player);
    assert!(c_string(first_error).contains("cannot play while player is empty"));
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_EMPTY);
    let second_error = waterfox_custom_player_last_error(player);
    assert_eq!(first_error, second_error);

    assert_eq!(waterfox_custom_player_close(player), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_CLOSED);
    assert_eq!(waterfox_custom_player_close(player), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_play(player), WATERFOX_CUSTOM_PLAYER_ERR_CLOSED);
    assert_eq!(waterfox_custom_player_acquire_frame(player, &mut info), WATERFOX_CUSTOM_PLAYER_ERR_CLOSED);
    waterfox_custom_player_release_frame(player);
    waterfox_custom_player_destroy(player);
}

#[test]
fn invalid_utf8_and_bad_config_are_handled() {
    let invalid = [0xffu8, 0u8];
    let config = WaterfoxCustomPlayerConfig {
        ffmpeg_bin: invalid.as_ptr() as *const c_char,
        ring_capacity: 4,
        max_width: 0,
        max_height: 0,
    };
    assert!(waterfox_custom_player_create(&config).is_null());

    let player = create_default();
    assert_eq!(
        waterfox_custom_player_load(player, invalid.as_ptr() as *const c_char, ptr::null()),
        WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT
    );
    assert!(c_string(waterfox_custom_player_last_error(player)).contains("UTF-8"));
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_EMPTY);

    let source = CString::new("/tmp/does-not-exist.mp4").unwrap();
    assert_eq!(
        waterfox_custom_player_load(player, source.as_ptr(), invalid.as_ptr() as *const c_char),
        WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT
    );
    assert!(c_string(waterfox_custom_player_last_error(player)).contains("extra_args"));

    assert_eq!(
        waterfox_custom_player_load(player, ptr::null(), ptr::null()),
        WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT
    );
    assert!(c_string(waterfox_custom_player_last_error(player)).contains("source"));

    assert_eq!(waterfox_custom_player_set_rate(player, f64::NAN), WATERFOX_CUSTOM_PLAYER_ERR_INVALID_ARGUMENT);
    assert_eq!(waterfox_custom_player_rate(player), 1.0);
    assert_eq!(waterfox_custom_player_set_volume(player, 0.5), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_volume(player), 0.5);
    assert_eq!(waterfox_custom_player_set_volume(player, 50.0), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_volume(player), 2.0);
    assert_eq!(waterfox_custom_player_set_rate(player, 10.0), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_rate(player), 4.0);
    waterfox_custom_player_destroy(player);

    let missing_config = WaterfoxCustomPlayerConfig {
        ffmpeg_bin: b"/nonexistent/waterfox-ffmpeg\0".as_ptr() as *const c_char,
        ring_capacity: 2,
        max_width: 0,
        max_height: 0,
    };
    let player = waterfox_custom_player_create(&missing_config);
    assert!(!player.is_null());
    assert_eq!(
        waterfox_custom_player_load(player, source.as_ptr(), ptr::null()),
        WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED
    );
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_ERROR);
    assert!(c_string(waterfox_custom_player_last_error(player)).contains("failed"));
    waterfox_custom_player_destroy(player);
}

fn find_ffmpeg() -> Option<PathBuf> {
    let mut candidates = Vec::new();
    if let Ok(path) = env::var("WATERFOX_FFMPEG_BIN") {
        if !path.is_empty() {
            candidates.push(PathBuf::from(path));
        }
    }
    candidates.push(PathBuf::from("ffmpeg"));
    if let Ok(home) = env::var("HOME") {
        candidates.push(PathBuf::from(&home).join(".local/bin/ffmpeg"));
    }
    candidates.push(PathBuf::from("/usr/bin/ffmpeg"));
    candidates.push(PathBuf::from("/usr/local/bin/ffmpeg"));
    for candidate in candidates {
        let works = Command::new(&candidate)
            .arg("-version")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false);
        if works {
            return Some(candidate);
        }
    }
    None
}

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let path = env::temp_dir().join(format!(
            "waterfox-custom-player-ffi-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&path).expect("create temp dir");
        TempDir { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn generate_clip(ffmpeg: &Path, output: &Path, duration_secs: f64) -> bool {
    let source = format!("testsrc=size=160x120:rate=25:duration={duration_secs}");
    Command::new(ffmpeg)
        .args(["-y", "-hide_banner", "-v", "error", "-f", "lavfi", "-i"])
        .arg(&source)
        .args(["-c:v", "mpeg4", "-q:v", "5", "-pix_fmt", "yuv420p"])
        .arg(output)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

fn wait_for_frame(player: *mut WaterfoxCustomPlayer, timeout: Duration) -> Option<WaterfoxCustomFrameInfo> {
    let deadline = Instant::now() + timeout;
    loop {
        let mut info = empty_info();
        let result = waterfox_custom_player_acquire_frame(player, &mut info);
        if result == 1 {
            return Some(info);
        }
        assert_eq!(result, 0, "acquire failed: {}", c_string(waterfox_custom_player_last_error(player)));
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn hold_until_frame(player: *mut WaterfoxCustomPlayer, timeout: Duration) -> WaterfoxCustomFrameInfo {
    let info = wait_for_frame(player, timeout).expect("frame within timeout");
    assert_eq!(info.width, 160);
    assert_eq!(info.height, 120);
    assert_eq!(info.stride, 640);
    assert_eq!(info.data_len, 640 * 120);
    assert!(!info.data.is_null());
    info
}

fn release_and_drain(player: *mut WaterfoxCustomPlayer) -> Option<u64> {
    let mut latest = None;
    loop {
        let mut info = empty_info();
        let result = waterfox_custom_player_acquire_frame(player, &mut info);
        if result == 1 {
            latest = Some(info.serial);
            waterfox_custom_player_release_frame(player);
        } else {
            assert_eq!(result, 0);
            break;
        }
    }
    latest
}

fn create_with_ffmpeg(ffmpeg: &Path, ring_capacity: u32, max_width: u32, max_height: u32) -> *mut WaterfoxCustomPlayer {
    let ffmpeg = CString::new(ffmpeg.to_string_lossy().as_bytes()).unwrap();
    let config = WaterfoxCustomPlayerConfig {
        ffmpeg_bin: ffmpeg.as_ptr(),
        ring_capacity,
        max_width,
        max_height,
    };
    let player = waterfox_custom_player_create(&config);
    assert!(!player.is_null());
    player
}

#[test]
fn ffi_play_pause_seek_stop_and_frame_access() {
    let Some(ffmpeg) = find_ffmpeg() else {
        eprintln!("skipping ffi_play_pause_seek_stop_and_frame_access: ffmpeg not found");
        return;
    };
    let temp = TempDir::new("roundtrip");
    let clip = temp.path().join("clip.mp4");
    assert!(generate_clip(&ffmpeg, &clip, 1.5));

    let player = create_with_ffmpeg(&ffmpeg, 4, 320, 240);
    let clip_c = CString::new(clip.to_string_lossy().as_bytes()).unwrap();
    let extra = CString::new("-threads 1").unwrap();
    assert_eq!(
        waterfox_custom_player_load(player, clip_c.as_ptr(), extra.as_ptr()),
        WATERFOX_CUSTOM_PLAYER_OK,
        "load failed: {}",
        c_string(waterfox_custom_player_last_error(player))
    );
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_READY);
    assert_eq!(c_string(waterfox_custom_player_state_name(waterfox_custom_player_state(player))), "ready");
    assert!(waterfox_custom_player_duration_ms(player) > 1000.0);
    assert_eq!(waterfox_custom_player_position_ms(player), 0.0);
    let mut info = empty_info();
    assert_eq!(waterfox_custom_player_acquire_frame(player, &mut info), 0);

    assert_eq!(waterfox_custom_player_play(player), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_PLAYING);
    let first = hold_until_frame(player, Duration::from_secs(5));
    assert!(first.serial > 0);
    assert!(first.pts_ms >= 0.0 && first.pts_ms < 500.0);
    assert!((first.duration_ms - 1000.0 / 24.0).abs() < 0.01);
    let pixel_sum = unsafe { std::slice::from_raw_parts(first.data, first.data_len) }
        .iter()
        .map(|&byte| byte as u64)
        .sum::<u64>();
    assert!(pixel_sum > 0);

    assert_eq!(
        waterfox_custom_player_acquire_frame(player, &mut info),
        WATERFOX_CUSTOM_PLAYER_ERR_FRAME_HELD
    );
    assert!(c_string(waterfox_custom_player_last_error(player)).contains("already acquired"));
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_PLAYING);
    let same_sum = unsafe { std::slice::from_raw_parts(first.data, first.data_len) }
        .iter()
        .map(|&byte| byte as u64)
        .sum::<u64>();
    assert_eq!(pixel_sum, same_sum);
    waterfox_custom_player_release_frame(player);

    let second = hold_until_frame(player, Duration::from_secs(5));
    assert!(second.serial > first.serial);
    assert!(second.pts_ms > first.pts_ms);
    waterfox_custom_player_release_frame(player);

    assert_eq!(waterfox_custom_player_set_rate(player, 1.5), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_rate(player), 1.5);
    assert_eq!(waterfox_custom_player_set_volume(player, 0.75), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_volume(player), 0.75);

    assert_eq!(waterfox_custom_player_pause(player), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_PAUSED);
    release_and_drain(player);
    let paused_position = waterfox_custom_player_position_ms(player);

    assert_eq!(waterfox_custom_player_seek(player, 1000.0), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_PAUSED);
    assert!((waterfox_custom_player_position_ms(player) - 1000.0).abs() < 0.001);
    let sought = hold_until_frame(player, Duration::from_secs(5));
    assert!((sought.pts_ms - 1000.0).abs() < 0.001, "pts {}", sought.pts_ms);
    assert!(sought.serial > first.serial);
    let held_bytes = unsafe { std::slice::from_raw_parts(sought.data, sought.data_len)[..1024].to_vec() };

    assert_eq!(waterfox_custom_player_stop(player), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_STOPPED);
    assert_eq!(waterfox_custom_player_position_ms(player), 0.0);
    let held_after_stop = unsafe { std::slice::from_raw_parts(sought.data, sought.data_len)[..1024].to_vec() };
    assert_eq!(held_bytes, held_after_stop);
    assert!(paused_position >= 0.0);
    waterfox_custom_player_release_frame(player);
    waterfox_custom_player_release_frame(player);

    let mut drained = empty_info();
    assert_eq!(waterfox_custom_player_acquire_frame(player, &mut drained), 0);

    assert_eq!(waterfox_custom_player_close(player), WATERFOX_CUSTOM_PLAYER_OK);
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_CLOSED);
    assert_eq!(waterfox_custom_player_play(player), WATERFOX_CUSTOM_PLAYER_ERR_CLOSED);
    assert_eq!(waterfox_custom_player_acquire_frame(player, &mut drained), WATERFOX_CUSTOM_PLAYER_ERR_CLOSED);
    waterfox_custom_player_destroy(player);
}

#[test]
fn ffi_enforces_max_dimensions_and_reports_missing_source() {
    let Some(ffmpeg) = find_ffmpeg() else {
        eprintln!("skipping ffi_enforces_max_dimensions_and_reports_missing_source: ffmpeg not found");
        return;
    };
    let temp = TempDir::new("limits");
    let clip = temp.path().join("clip.mp4");
    assert!(generate_clip(&ffmpeg, &clip, 0.5));
    let clip_c = CString::new(clip.to_string_lossy().as_bytes()).unwrap();

    let limited = create_with_ffmpeg(&ffmpeg, 2, 100, 240);
    assert_eq!(
        waterfox_custom_player_load(limited, clip_c.as_ptr(), ptr::null()),
        WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED
    );
    assert_eq!(waterfox_custom_player_state(limited), WATERFOX_CUSTOM_PLAYER_STATE_ERROR);
    assert!(c_string(waterfox_custom_player_last_error(limited)).contains("configured maximum"));
    waterfox_custom_player_destroy(limited);

    let player = create_with_ffmpeg(&ffmpeg, 2, 0, 0);
    let missing = CString::new(temp.path().join("missing.mp4").to_string_lossy().as_bytes()).unwrap();
    assert_eq!(
        waterfox_custom_player_load(player, missing.as_ptr(), ptr::null()),
        WATERFOX_CUSTOM_PLAYER_ERR_LOAD_FAILED
    );
    assert_eq!(waterfox_custom_player_state(player), WATERFOX_CUSTOM_PLAYER_STATE_ERROR);
    assert!(!c_string(waterfox_custom_player_last_error(player)).is_empty());
    waterfox_custom_player_destroy(player);
}

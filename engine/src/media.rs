//! Media backend: FFmpeg subprocess decoder -> RGBA frames.
//!
//! The engine owns a single Player instance per media element. The embedder
//! paints the frames as a texture inside its own scene graph (no native video
//! overlay), and can hand the same instance to a fullscreen / PiP surface
//! without reopening or re-buffering.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const OUTPUT_FPS: f64 = 15.0;
const RECORDING_STOP_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Clone)]
struct Frame {
    data: Arc<[u8]>,
    width: u32,
    height: u32,
    pts_ms: f64,
    serial: u64,
}

struct Ctl {
    playing: bool,
    rate: f64,
    start_ms: f64,
    generation: u64,
    closed: bool,
    needs_frame: bool,
    volume: f64,
}

struct Shared {
    ctl: Mutex<Ctl>,
    cv: Condvar,
    frame: Mutex<Frame>,
    child: Mutex<Option<Child>>,
    audio_children: Mutex<Vec<Child>>,
}

pub struct FrameView {
    pub ptr: *const u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    pub pts_ms: f64,
    pub serial: u64,
    pub duration_ms: f64,
}

pub struct Player {
    shared: Arc<Shared>,
    source: String,
    recording: Mutex<Option<Recording>>,
    thread: Option<JoinHandle<()>>,
    pub width: u32,
    pub height: u32,
    pub duration_ms: f64,
    last_lent: Mutex<Arc<[u8]>>,
}

/// A separate FFmpeg subprocess that copies the source (from the requested
/// position) into an output container. Stopping writes `q` to FFmpeg's stdin
/// so the muxer can finalize headers/trailers cleanly, then falls back to
/// killing the process if it does not exit in time.
struct Recording {
    child: Child,
    output_path: String,
}

impl Recording {
    fn start(source: &str, start_ms: f64, output_path: &str) -> Result<Recording, String> {
        let source = source.trim();
        if source.is_empty() {
            return Err("media source is empty".into());
        }
        let output_path = output_path.trim();
        if output_path.is_empty() {
            return Err("recording output path is empty".into());
        }
        let out = Path::new(output_path);
        if out.is_dir() || output_path.ends_with('/') || output_path.ends_with('\\') {
            return Err(format!("recording output path is a directory: {output_path}"));
        }
        if let Some(parent) = out.parent() {
            if !parent.as_os_str().is_empty() && !parent.exists() {
                std::fs::create_dir_all(parent).map_err(|e| {
                    format!("could not create recording directory {}: {e}", parent.display())
                })?;
            }
        }
        let ext = out
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let start_sec = if start_ms.is_finite() && start_ms > 0.0 {
            start_ms / 1000.0
        } else {
            0.0
        };
        let ss = format!("{:.3}", start_sec);

        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-y", "-v", "error"]);
        if start_sec > 0.0 {
            cmd.args(["-ss", &ss]);
        }
        cmd.args(["-i", source, "-map", "0:v?", "-map", "0:a?", "-c", "copy"]);
        match ext.as_str() {
            "mp4" | "m4v" | "mov" => {
                cmd.args(["-movflags", "+faststart", "-avoid_negative_ts", "make_zero"]);
            }
            "" => {
                // No extension: force MP4 so FFmpeg does not fail guessing a muxer.
                cmd.args(["-f", "mp4", "-movflags", "+faststart", "-avoid_negative_ts", "make_zero"]);
            }
            _ => {}
        }
        cmd.arg(output_path)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let child = cmd
            .spawn()
            .map_err(|e| format!("failed to start ffmpeg recording: {e}"))?;
        Ok(Recording {
            child,
            output_path: output_path.to_string(),
        })
    }

    fn stop(mut self) -> Result<String, String> {
        // Ask FFmpeg to quit gracefully so the container is finalized.
        if let Some(mut stdin) = self.child.stdin.take() {
            let _ = stdin.write_all(b"q\n");
            let _ = stdin.flush();
        }
        let deadline = Instant::now() + RECORDING_STOP_TIMEOUT;
        let mut status = None;
        let mut exited = false;
        loop {
            match self.child.try_wait() {
                Ok(Some(st)) => {
                    exited = true;
                    status = Some(st);
                    break;
                }
                Ok(None) => {
                    if Instant::now() >= deadline {
                        break;
                    }
                    thread::sleep(Duration::from_millis(25));
                }
                Err(_) => break,
            }
        }
        if !exited {
            let _ = self.child.kill();
            status = self.child.wait().ok();
        }
        let path = self.output_path.clone();
        match std::fs::metadata(&path) {
            Ok(meta) if meta.len() > 0 => Ok(path),
            Ok(_) => {
                let _ = std::fs::remove_file(&path);
                Err(format!("recording produced an empty file: {path}"))
            }
            Err(_) => {
                let suffix = match status {
                    Some(st) if !st.success() => format!(" (ffmpeg {st})"),
                    _ => String::new(),
                };
                Err(format!(
                    "recording failed{suffix}; no output written to {path}"
                ))
            }
        }
    }
}

impl Player {
    pub fn open(path: &str, width: u32, height: u32) -> Result<Player, String> {
        let w = width.max(16);
        let h = height.max(16);
        let duration_ms = probe_duration_ms(path).unwrap_or(0.0);
        let blank: Arc<[u8]> = Arc::from(vec![0u8; (w as usize) * (h as usize) * 4].into_boxed_slice());
        let shared = Arc::new(Shared {
            ctl: Mutex::new(Ctl {
                playing: false,
                rate: 1.0,
                start_ms: 0.0,
                generation: 0,
                closed: false,
                needs_frame: false,
                volume: 1.0,
            }),
            cv: Condvar::new(),
            frame: Mutex::new(Frame {
                data: blank.clone(),
                width: w,
                height: h,
                pts_ms: 0.0,
                serial: 0,
            }),
            child: Mutex::new(None),
            audio_children: Mutex::new(Vec::new()),
        });
        let thread = {
            let sh = shared.clone();
            let p = path.to_string();
            thread::spawn(move || decoder_loop(sh, p, w, h))
        };
        Ok(Player {
            shared,
            source: path.to_string(),
            recording: Mutex::new(None),
            thread: Some(thread),
            width: w,
            height: h,
            duration_ms,
            last_lent: Mutex::new(blank),
        })
    }

    /// Start recording the open media source from the current playback
    /// position into `path` using a separate FFmpeg subprocess.
    pub fn start_recording(&self, path: &str) -> Result<(), String> {
        if self.shared.ctl.lock().unwrap().closed {
            return Err("player is closed".into());
        }
        let mut guard = self.recording.lock().unwrap();
        if guard.is_some() {
            return Err("recording already active".into());
        }
        let rec = Recording::start(&self.source, self.position_ms(), path)?;
        *guard = Some(rec);
        Ok(())
    }

    /// Stop the active recording and return the saved output path.
    pub fn stop_recording(&self) -> Result<Option<String>, String> {
        let active = self.recording.lock().unwrap().take();
        match active {
            Some(rec) => rec.stop().map(Some),
            None => Err("not recording".into()),
        }
    }

    pub fn is_recording(&self) -> bool {
        self.recording.lock().unwrap().is_some()
    }

    pub fn source(&self) -> &str {
        &self.source
    }

    fn kill_child(&self) {
        if let Some(mut ch) = self.shared.child.lock().unwrap().take() {
            let _ = ch.kill();
            let _ = ch.wait();
        }
        kill_audio(&self.shared);
    }

    /// 0.0 = muted, 1.0 = normal, up to 2.0. Restarts the audio stream at the
    /// current position so the FFmpeg `volume` filter picks up the new value.
    pub fn set_volume(&self, volume: f64) {
        let volume = if volume.is_finite() { volume.clamp(0.0, 2.0) } else { 1.0 };
        let mut c = self.shared.ctl.lock().unwrap();
        if c.closed || (c.volume - volume).abs() < 1e-3 {
            return;
        }
        let pts = self.shared.frame.lock().unwrap().pts_ms;
        c.start_ms = pts;
        c.volume = volume;
        c.generation = c.generation.wrapping_add(1);
        drop(c);
        self.kill_child();
        self.shared.cv.notify_all();
    }

    pub fn play(&self) {
        let mut c = self.shared.ctl.lock().unwrap();
        if c.closed || c.playing {
            return;
        }
        c.playing = true;
        c.generation = c.generation.wrapping_add(1);
        drop(c);
        self.kill_child();
        self.shared.cv.notify_all();
    }

    pub fn pause(&self) {
        let mut c = self.shared.ctl.lock().unwrap();
        if c.closed || !c.playing {
            return;
        }
        let pts = self.shared.frame.lock().unwrap().pts_ms;
        c.start_ms = pts;
        c.playing = false;
        c.generation = c.generation.wrapping_add(1);
        drop(c);
        self.kill_child();
        self.shared.cv.notify_all();
    }

    pub fn seek(&self, ms: f64) {
        let mut c = self.shared.ctl.lock().unwrap();
        if c.closed {
            return;
        }
        let mut target = ms.max(0.0);
        if self.duration_ms > 0.0 && target > self.duration_ms {
            target = self.duration_ms;
        }
        c.start_ms = target;
        if !c.playing {
            // Paused scrub: decode a single frame at the new position.
            c.needs_frame = true;
        }
        c.generation = c.generation.wrapping_add(1);
        drop(c);
        self.kill_child();
        self.shared.cv.notify_all();
        // If paused we keep the current image on screen until the scratch
        // frame for the new position has been decoded (no black flash).
    }

    pub fn set_rate(&self, rate: f64) {
        let rate = if rate.is_finite() { rate.clamp(0.25, 4.0) } else { 1.0 };
        let mut c = self.shared.ctl.lock().unwrap();
        if c.closed || (c.rate - rate).abs() < 1e-3 {
            return;
        }
        let pts = self.shared.frame.lock().unwrap().pts_ms;
        c.start_ms = pts;
        c.rate = rate;
        c.generation = c.generation.wrapping_add(1);
        drop(c);
        self.kill_child();
        self.shared.cv.notify_all();
    }

    pub fn is_playing(&self) -> bool {
        self.shared.ctl.lock().unwrap().playing
    }

    pub fn position_ms(&self) -> f64 {
        self.shared.frame.lock().unwrap().pts_ms
    }

    pub fn frame_view(&self) -> FrameView {
        let f = self.shared.frame.lock().unwrap();
        let mut lent = self.last_lent.lock().unwrap();
        *lent = f.data.clone();
        let ptr = lent.as_ptr();
        let len = lent.len();
        FrameView {
            ptr,
            len,
            width: f.width,
            height: f.height,
            pts_ms: f.pts_ms,
            serial: f.serial,
            duration_ms: self.duration_ms,
        }
    }

    pub fn close(&self) {
        let mut c = self.shared.ctl.lock().unwrap();
        c.closed = true;
        c.playing = false;
        c.generation = c.generation.wrapping_add(1);
        drop(c);
        self.kill_child();
        let _ = self.stop_recording();
        self.shared.cv.notify_all();
    }
}

impl Drop for Player {
    fn drop(&mut self) {
        self.close();
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

// ---------------------------------------------------------------------------
// Recording C FFI
//
// Two entry points are exported:
//  - `player_*_recording` operate on a `*mut Player` handle (for embedders that
//    own the raw handle).
//  - `media_recording_*` operate on a session id + source path/position. The
//    Flutter `PlayerController` uses these because the `EnginePlayer` wrapper
//    keeps its native handle private.
// ---------------------------------------------------------------------------

static RECORDING_LAST_ERROR: Mutex<String> = Mutex::new(String::new());
static SESSION_RECORDINGS: OnceLock<Mutex<HashMap<u64, Recording>>> = OnceLock::new();

fn session_recordings() -> &'static Mutex<HashMap<u64, Recording>> {
    SESSION_RECORDINGS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn set_recording_error(message: String) {
    if let Ok(mut guard) = RECORDING_LAST_ERROR.lock() {
        *guard = message;
    }
}

fn recording_error() -> String {
    RECORDING_LAST_ERROR
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default()
}

fn to_c_string(s: String) -> *mut c_char {
    let mut bytes: Vec<u8> = s.into_bytes();
    bytes.retain(|&b| b != 0);
    CString::new(bytes)
        .map(|c| c.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

unsafe fn cstr_arg<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        None
    } else {
        CStr::from_ptr(p).to_str().ok()
    }
}

#[no_mangle]
pub extern "C" fn player_start_recording(p: *mut Player, path: *const c_char) -> i32 {
    if p.is_null() {
        set_recording_error("player handle is null".into());
        return -1;
    }
    let Some(path) = (unsafe { cstr_arg(path) }) else {
        set_recording_error("invalid recording output path".into());
        return -1;
    };
    match unsafe { &*p }.start_recording(path) {
        Ok(()) => 0,
        Err(e) => {
            set_recording_error(e);
            -1
        }
    }
}

/// Stop a handle-based recording. Returns the saved path (caller frees with
/// `media_recording_free_string`) or null on error (see
/// `media_recording_last_error`).
#[no_mangle]
pub extern "C" fn player_stop_recording(p: *mut Player) -> *mut c_char {
    if p.is_null() {
        set_recording_error("player handle is null".into());
        return std::ptr::null_mut();
    }
    match unsafe { &*p }.stop_recording() {
        Ok(Some(path)) => to_c_string(path),
        Ok(None) => {
            set_recording_error("not recording".into());
            std::ptr::null_mut()
        }
        Err(e) => {
            set_recording_error(e);
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn player_is_recording(p: *mut Player) -> i32 {
    if p.is_null() {
        return 0;
    }
    if unsafe { &*p }.is_recording() {
        1
    } else {
        0
    }
}

#[no_mangle]
pub extern "C" fn media_recording_start(
    session_id: u64,
    source: *const c_char,
    start_ms: f64,
    output_path: *const c_char,
) -> i32 {
    let Some(source) = (unsafe { cstr_arg(source) }) else {
        set_recording_error("invalid recording source".into());
        return -1;
    };
    let Some(output_path) = (unsafe { cstr_arg(output_path) }) else {
        set_recording_error("invalid recording output path".into());
        return -1;
    };
    let mut map = session_recordings().lock().unwrap();
    if map.contains_key(&session_id) {
        set_recording_error("recording already active".into());
        return -1;
    }
    match Recording::start(source, start_ms, output_path) {
        Ok(rec) => {
            map.insert(session_id, rec);
            0
        }
        Err(e) => {
            set_recording_error(e);
            -1
        }
    }
}

/// Stop a session recording. Returns the saved output path (free with
/// `media_recording_free_string`) or null on error.
#[no_mangle]
pub extern "C" fn media_recording_stop(session_id: u64) -> *mut c_char {
    let active = {
        let mut map = session_recordings().lock().unwrap();
        map.remove(&session_id)
    };
    let Some(rec) = active else {
        set_recording_error("not recording".into());
        return std::ptr::null_mut();
    };
    match rec.stop() {
        Ok(path) => to_c_string(path),
        Err(e) => {
            set_recording_error(e);
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn media_recording_is_active(session_id: u64) -> i32 {
    let map = session_recordings().lock().unwrap();
    if map.contains_key(&session_id) {
        1
    } else {
        0
    }
}

#[no_mangle]
pub extern "C" fn media_recording_last_error() -> *mut c_char {
    to_c_string(recording_error())
}

#[no_mangle]
pub extern "C" fn media_recording_free_string(p: *mut c_char) {
    if !p.is_null() {
        unsafe {
            let _ = CString::from_raw(p);
        }
    }
}

fn probe_duration_ms(path: &str) -> Option<f64> {
    let out = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=nw=1:nk=1",
            path,
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
    s.parse::<f64>().ok().map(|sec| sec * 1000.0)
}

fn decoder_loop(shared: Arc<Shared>, path: String, w: u32, h: u32) {
    let frame_bytes = (w as usize) * (h as usize) * 4;
    loop {
        let (playing, rate, start_ms, gen, closed, needs_frame, volume) = {
            let c = shared.ctl.lock().unwrap();
            (
                c.playing,
                c.rate,
                c.start_ms,
                c.generation,
                c.closed,
                c.needs_frame,
                c.volume,
            )
        };
        if closed {
            break;
        }
        if !playing && !needs_frame {
            let c = shared.ctl.lock().unwrap();
            let _ = shared.cv.wait_timeout(c, Duration::from_millis(20));
            continue;
        }
        let paused_single = !playing;

        let vf = format!("setpts=PTS/{:.3},scale={}:{}", rate, w, h);
        let ss = format!("{:.3}", start_ms / 1000.0);
        let fps_s = format!("{:.3}", OUTPUT_FPS);
        let mut cmd = Command::new("ffmpeg");
        cmd.args([
            "-v", "error", "-nostdin", "-ss", &ss, "-i", &path, "-an", "-vf", &vf, "-r", &fps_s,
            "-f", "rawvideo", "-pix_fmt", "rgba", "-",
        ]);
        cmd.stdout(Stdio::piped())
            .stderr(Stdio::null())
            .stdin(Stdio::null());
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(_) => {
                // ffmpeg missing: wait a bit and retry; UI keeps last frame.
                thread::sleep(Duration::from_millis(200));
                continue;
            }
        };
        let mut stdout = match child.stdout.take() {
            Some(s) => s,
            None => {
                let _ = child.kill();
                let _ = child.wait();
                continue;
            }
        };
        *shared.child.lock().unwrap() = Some(child);
        if playing && !paused_single {
            spawn_audio(&shared, &path, start_ms, rate, volume);
        }

        let mut buf = vec![0u8; frame_bytes];
        let mut frame_i: u64 = 0;
        let wall_start = Instant::now();
        let mut eof = false;

        loop {
            let (cur_gen, cur_playing, closed_now) = {
                let c = shared.ctl.lock().unwrap();
                (c.generation, c.playing, c.closed)
            };
            if closed_now || cur_gen != gen {
                break;
            }
            if !cur_playing && !paused_single {
                break;
            }
            if stdout.read_exact(&mut buf).is_err() {
                eof = true;
                break;
            }
            let pts = start_ms + (frame_i as f64) * 1000.0 * rate / OUTPUT_FPS;
            {
                let mut f = shared.frame.lock().unwrap();
                f.serial = f.serial.wrapping_add(1);
                f.data = Arc::from(buf.clone().into_boxed_slice());
                f.width = w;
                f.height = h;
                f.pts_ms = pts;
            }
            frame_i += 1;
            if paused_single {
                let mut c = shared.ctl.lock().unwrap();
                if c.generation == gen {
                    c.needs_frame = false;
                }
                break;
            }

            // Pace frames to wall clock so playback is real time.
            let target = Duration::from_secs_f64(frame_i as f64 / OUTPUT_FPS);
            loop {
                let elapsed = wall_start.elapsed();
                if elapsed >= target {
                    break;
                }
                let (cur_gen, cur_playing, closed_now) = {
                    let c = shared.ctl.lock().unwrap();
                    (c.generation, c.playing, c.closed)
                };
                if closed_now || cur_gen != gen || !cur_playing {
                    break;
                }
                let remaining = target - elapsed;
                thread::sleep(remaining.min(Duration::from_millis(6)));
            }
        }

        if let Some(mut ch) = shared.child.lock().unwrap().take() {
            let _ = ch.kill();
            let _ = ch.wait();
        }
        kill_audio(&shared);

        if eof && !paused_single {
            let mut c = shared.ctl.lock().unwrap();
            if c.generation == gen && !c.closed {
                // Reached end of stream; keep last frame.
                c.playing = false;
                if let Some(mut ch) = shared.child.lock().unwrap().take() {
                    let _ = ch.kill();
                    let _ = ch.wait();
                }
                kill_audio(&shared);
            }
            drop(c);
        }
    }
}

fn kill_audio(shared: &Arc<Shared>) {
    let children: Vec<Child> = {
        let mut guard = shared.audio_children.lock().unwrap();
        std::mem::take(&mut *guard)
    };
    for mut child in children {
        let _ = child.kill();
        let _ = child.wait();
    }
}

/// Audio output sink: external command that reads raw PCM (s16le, 48 kHz,
/// stereo) from stdin. Configure with AUDIO_SINK_BIN / AUDIO_SINK_ARGS, else
/// auto-detect ffplay / aplay / paplay. Returns None when no sink exists
/// (playback stays video-only).
fn audio_sink_command() -> Option<(String, Vec<String>)> {
    if let Ok(bin) = std::env::var("AUDIO_SINK_BIN") {
        if !bin.trim().is_empty() {
            let args = std::env::var("AUDIO_SINK_ARGS")
                .unwrap_or_default()
                .split_whitespace()
                .map(|s| s.to_string())
                .collect();
            return Some((bin, args));
        }
    }
    let known: [(&str, &[&str]); 3] = [
        (
            "ffplay",
            &[
                "-nodisp", "-autoexit", "-loglevel", "quiet", "-f", "s16le", "-ar", "48000", "-ac",
                "2", "pipe:0",
            ],
        ),
        ("aplay", &["-q", "-t", "raw", "-f", "S16_LE", "-r", "48000", "-c", "2"]),
        ("paplay", &["--raw", "--format=s16le", "--rate=48000", "--channels=2"]),
    ];
    for (bin, args) in known.iter() {
        let found = Command::new(bin)
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
            || Command::new(bin)
                .arg("--version")
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
        if found {
            return Some((bin.to_string(), args.iter().map(|s| s.to_string()).collect()));
        }
    }
    None
}

/// Spawn the audio decode + sink pipeline for the current generation.
/// The FFmpeg audio decoder writes s16le PCM into the sink's stdin; the sink
/// blocks on real-time playback, which naturally paces the audio stream.
fn spawn_audio(shared: &Arc<Shared>, path: &str, start_ms: f64, rate: f64, volume: f64) {
    let Some((sink_bin, sink_args)) = audio_sink_command() else { return };
    let mut sink = match Command::new(&sink_bin)
        .args(&sink_args)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(c) => c,
        Err(_) => return,
    };
    let mut sink_in = match sink.stdin.take() {
        Some(s) => s,
        None => {
            let _ = sink.kill();
            let _ = sink.wait();
            return;
        }
    };

    let mut filters: Vec<String> = Vec::new();
    if (volume - 1.0).abs() > 1e-3 {
        filters.push(format!("volume={:.3}", volume.clamp(0.0, 2.0)));
    }
    let mut r = rate.clamp(0.25, 4.0);
    while r > 2.0 {
        filters.push("atempo=2.0".into());
        r /= 2.0;
    }
    while r < 0.5 {
        filters.push("atempo=0.5".into());
        r /= 0.5;
    }
    if (r - 1.0).abs() > 1e-3 {
        filters.push(format!("atempo={:.4}", r));
    }

    let ss = format!("{:.3}", start_ms / 1000.0);
    let mut cmd = Command::new("ffmpeg");
    cmd.args([
        "-v", "error", "-nostdin", "-ss", &ss, "-i", path, "-vn", "-ac", "2", "-ar", "48000",
    ]);
    if !filters.is_empty() {
        cmd.args(["-af", &filters.join(",")]);
    }
    cmd.args(["-f", "s16le", "-"]);
    cmd.stdout(Stdio::piped())
        .stderr(Stdio::null())
        .stdin(Stdio::null());
    let mut decoder = match cmd.spawn() {
        Ok(c) => c,
        Err(_) => {
            let _ = sink.kill();
            let _ = sink.wait();
            return;
        }
    };
    let mut decoder_out = match decoder.stdout.take() {
        Some(s) => s,
        None => {
            let _ = decoder.kill();
            let _ = decoder.wait();
            let _ = sink.kill();
            let _ = sink.wait();
            return;
        }
    };
    {
        let mut guard = shared.audio_children.lock().unwrap();
        guard.push(decoder);
        guard.push(sink);
    }
    thread::spawn(move || {
        let mut buf = [0u8; 8192];
        loop {
            match decoder_out.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if std::io::Write::write_all(&mut sink_in, &buf[..n]).is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    });
}

// ---------------------------------------------------------------------------
// Media Source Extensions (MSE) backend
//
// `MseSession` is the native side of the JS `MediaSource` / `SourceBuffer`
// bridge. Chunks delivered by `engine_js_take_mse_chunks` (or directly by the
// Flutter `MsePlayerController`) are appended in order to a temp container
// file. The Flutter shell opens that path with the regular FFmpeg `Player`
// pipeline; the session itself probes duration/dimensions with ffprobe and
// tracks readyState/error/buffered ranges.
// ---------------------------------------------------------------------------

static MSE_SESSIONS: OnceLock<Mutex<HashMap<u64, Arc<MseSession>>>> = OnceLock::new();
static MSE_NEXT_ID: AtomicU64 = AtomicU64::new(1);
static MSE_LAST_ERROR: Mutex<String> = Mutex::new(String::new());

fn mse_sessions() -> &'static Mutex<HashMap<u64, Arc<MseSession>>> {
    MSE_SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn mse_next_id() -> u64 {
    MSE_NEXT_ID.fetch_add(1, Ordering::Relaxed)
}

fn set_mse_error(message: impl Into<String>) {
    if let Ok(mut guard) = MSE_LAST_ERROR.lock() {
        *guard = message.into();
    }
}

fn mse_error() -> String {
    MSE_LAST_ERROR
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default()
}

fn mse_json_number(n: f64) -> String {
    if !n.is_finite() {
        return "null".into();
    }
    if n == n.trunc() && n.abs() < 1e15 {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

#[derive(Clone)]
struct MseSourceBuffer {
    id: u32,
    mime: String,
    path: String,
    bytes_written: u64,
    chunks: u64,
    removed: bool,
}

struct MseSessionState {
    ready_state: String,
    error: Option<String>,
    declared_duration_ms: Option<f64>,
    probed_duration_ms: f64,
    width: u32,
    height: u32,
    decoding: bool,
    dir: PathBuf,
    source_buffers: BTreeMap<u32, MseSourceBuffer>,
    main_buffer: Option<u32>,
    removed_ranges: Vec<(f64, f64)>,
    last_probe: Option<Instant>,
    encrypted: bool,
    keys: Vec<MediaDrmKey>,
    decrypted_path: Option<String>,
    decrypt_sig: Option<String>,
    decrypt_error: Option<String>,
}

impl MseSessionState {
    fn duration_ms(&self) -> f64 {
        if self.probed_duration_ms > 0.0 {
            self.probed_duration_ms
        } else {
            self.declared_duration_ms.unwrap_or(0.0)
        }
    }

    fn raw_temp_path(&self) -> String {
        self.main_buffer
            .and_then(|id| self.source_buffers.get(&id))
            .map(|sb| sb.path.clone())
            .unwrap_or_default()
    }

    /// Effective path ffmpeg should decode. Encrypted sessions expose the
    /// decrypted/repackage temp file only once a key has been applied
    /// successfully, never the raw ciphertext.
    fn temp_path(&self) -> String {
        if self.encrypted {
            self.decrypted_path.clone().unwrap_or_default()
        } else {
            self.raw_temp_path()
        }
    }
}

/// An external content key supplied by EME/CDM (or a host app) for CENC
/// decryption. Both the key id and content key must be 16 bytes of hex.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MediaDrmKey {
    pub kid: String,
    pub key: String,
}

fn normalize_hex_16(value: &str, what: &str) -> Result<String, String> {
    let trimmed = value.trim();
    let stripped = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
        .unwrap_or(trimmed);
    if stripped.len() != 32 {
        return Err(format!(
            "{what} must be 16 bytes (32 hex chars), got {} chars",
            stripped.len()
        ));
    }
    if !stripped.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(format!("{what} must be hexadecimal, got {value:?}"));
    }
    Ok(stripped.to_ascii_lowercase())
}

impl MediaDrmKey {
    pub fn parse(kid_hex: &str, key_hex: &str) -> Result<MediaDrmKey, String> {
        let kid = normalize_hex_16(kid_hex, "key id")?;
        let key = normalize_hex_16(key_hex, "content key")?;
        Ok(MediaDrmKey { kid, key })
    }
}

fn mime_is_encrypted(mime: &str) -> bool {
    mime.to_ascii_lowercase().contains("encrypted")
}

fn file_has_media_boxes(path: &str) -> bool {
    let Ok(data) = fs::read(path) else {
        return false;
    };
    let has = |needle: &[u8; 4]| data.windows(4).any(|w| w == needle);
    has(b"moof") || has(b"mdat")
}

fn summarize_ffmpeg_stderr(stderr: &[u8]) -> String {
    let text = String::from_utf8_lossy(stderr);
    let line = text
        .lines()
        .map(|l| l.trim())
        .find(|l| !l.is_empty())
        .unwrap_or("ffmpeg reported an error");
    let shortened: String = line.chars().take(220).collect();
    if line.chars().count() > 220 {
        format!("{shortened}...")
    } else {
        shortened
    }
}

fn validate_decodable_media(path: &str) -> Result<(), String> {
    let out = Command::new("ffmpeg")
        .args([
            "-v", "error", "-xerror", "-nostdin", "-i", path, "-t", "1", "-f", "null", "-",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| format!("could not run ffmpeg to validate decrypted media: {e}"))?;
    let stderr = String::from_utf8_lossy(&out.stderr);
    if !out.status.success() || !stderr.trim().is_empty() {
        let detail = if stderr.trim().is_empty() {
            format!("ffmpeg exited with {}", out.status)
        } else {
            summarize_ffmpeg_stderr(&out.stderr)
        };
        return Err(detail);
    }
    Ok(())
}

fn decrypt_cenc_once(
    input: &str,
    output: &str,
    flag: &str,
    value: &str,
) -> Result<(), String> {
    let _ = fs::remove_file(output);
    let mut child = Command::new("ffmpeg")
        .args([
            "-v", "error", "-y", flag, value, "-i", input, "-map", "0", "-c", "copy",
            "-movflags", "+faststart", "-f", "mp4", output,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("could not spawn ffmpeg for CENC decryption: {e}"))?;
    let mut stderr_buf = Vec::new();
    if let Some(mut pipe) = child.stderr.take() {
        let _ = pipe.read_to_end(&mut stderr_buf);
    }
    let wait_ok = child.wait().map(|s| s.success()).unwrap_or(false);
    let output_ok = fs::metadata(output).map(|m| m.len() > 0).unwrap_or(false);
    let stderr_clean = String::from_utf8_lossy(&stderr_buf).trim().to_string();
    if !wait_ok || !output_ok || !stderr_clean.is_empty() {
        let _ = fs::remove_file(output);
        let detail = if !stderr_clean.is_empty() {
            summarize_ffmpeg_stderr(&stderr_buf)
        } else if !output_ok {
            "ffmpeg produced no decrypted output".to_string()
        } else {
            "ffmpeg exited with failure".to_string()
        };
        return Err(format!(
            "CENC decryption failed (wrong content key or unsupported encryption): {detail}"
        ));
    }
    if let Err(e) = validate_decodable_media(output) {
        let _ = fs::remove_file(output);
        return Err(format!(
            "CENC decryption failed: decrypted stream could not be decoded (wrong content key?): {e}"
        ));
    }
    Ok(())
}

fn decrypt_cenc_file(input: &str, output: &str, keys: &[MediaDrmKey]) -> Result<(), String> {
    if keys.is_empty() {
        return Err("encrypted media requires a content key (add_key)".into());
    }
    if keys.len() == 1 {
        return decrypt_cenc_once(input, output, "-decryption_key", &keys[0].key);
    }
    // Match drm.rs's KID->key dictionary first, then fall back to trying each
    // key individually (some FFmpeg builds reject unknown KIDs in the dict).
    let dict = keys
        .iter()
        .map(|k| format!("{}={}", k.kid, k.key))
        .collect::<Vec<_>>()
        .join(":");
    let first_err = match decrypt_cenc_once(input, output, "-decryption_keys", &dict) {
        Ok(()) => return Ok(()),
        Err(e) => e,
    };
    let mut last_err = first_err;
    for key in keys {
        match decrypt_cenc_once(input, output, "-decryption_key", &key.key) {
            Ok(()) => return Ok(()),
            Err(e) => last_err = e,
        }
    }
    Err(last_err)
}

pub struct MseSession {
    id: u64,
    state: Mutex<MseSessionState>,
}

impl MseSession {
    /// Create a native MSE session with a fresh temporary directory.
    pub fn new() -> Result<MseSession, String> {
        let id = mse_next_id();
        MseSession::with_id(id)
    }

    fn with_id(id: u64) -> Result<MseSession, String> {
        let dir = std::env::temp_dir().join(format!("rb-mse-{}-{}", std::process::id(), id));
        if dir.exists() {
            let _ = fs::remove_dir_all(&dir);
        }
        fs::create_dir_all(&dir)
            .map_err(|e| format!("could not create MSE temp directory {}: {e}", dir.display()))?;
        Ok(MseSession {
            id,
            state: Mutex::new(MseSessionState {
                ready_state: "open".into(),
                error: None,
                declared_duration_ms: None,
                probed_duration_ms: 0.0,
                width: 0,
                height: 0,
                decoding: false,
                dir,
                source_buffers: BTreeMap::new(),
                main_buffer: None,
                removed_ranges: Vec::new(),
                last_probe: None,
                encrypted: false,
                keys: Vec::new(),
                decrypted_path: None,
                decrypt_sig: None,
                decrypt_error: None,
            }),
        })
    }

    pub fn id(&self) -> u64 {
        self.id
    }

    fn lock_state(&self) -> std::sync::MutexGuard<'_, MseSessionState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn fail_locked(&self, state: &mut MseSessionState, message: impl Into<String>) -> String {
        let message = message.into();
        state.error = Some(message.clone());
        message
    }

    fn add_source_buffer_locked(
        &self,
        state: &mut MseSessionState,
        source_buffer_id: u32,
        mime: &str,
    ) -> Result<(), String> {
        let mime = mime.trim();
        if mime.is_empty() {
            return Err("empty MIME type".into());
        }
        if !is_type_supported(mime) {
            return Err(format!("unsupported MIME type: {mime}"));
        }
        if state.source_buffers.contains_key(&source_buffer_id) {
            return Err(format!("source buffer {source_buffer_id} already exists"));
        }
        if mime_is_encrypted(mime) {
            state.encrypted = true;
        }
        let ext = container_extension(mime);
        let path = state.dir.join(format!("source-{source_buffer_id}.{ext}"));
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .map_err(|e| format!("could not create MSE temp file {}: {e}", path.display()))?;
        state.source_buffers.insert(
            source_buffer_id,
            MseSourceBuffer {
                id: source_buffer_id,
                mime: mime.to_string(),
                path: path.to_string_lossy().to_string(),
                bytes_written: 0,
                chunks: 0,
                removed: false,
            },
        );
        if state.main_buffer.is_none() {
            state.main_buffer = Some(source_buffer_id);
        }
        Ok(())
    }

    pub fn add_source_buffer(&self, source_buffer_id: u32, mime: &str) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if state.ready_state == "ended" {
            return Err(self.fail_locked(&mut state, "MediaSource has ended"));
        }
        let sb_id = if source_buffer_id == 0 {
            state.source_buffers.keys().next_back().copied().unwrap_or(0) + 1
        } else {
            source_buffer_id
        };
        match self.add_source_buffer_locked(&mut state, sb_id, mime) {
            Ok(()) => Ok(()),
            Err(e) => Err(self.fail_locked(&mut state, e)),
        }
    }

    /// Append raw init/media bytes for a source buffer. Init segments and
    /// media segments are written in arrival order, so FFmpeg can probe the
    /// accumulated temp file.
    pub fn append_chunk(
        &self,
        source_buffer_id: u32,
        mime: &str,
        data: &[u8],
    ) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if state.ready_state == "ended" {
            return Err(self.fail_locked(&mut state, "MediaSource has ended"));
        }
        let sb_id = if source_buffer_id == 0 {
            state.source_buffers.keys().next_back().copied().unwrap_or(0) + 1
        } else {
            source_buffer_id
        };
        let given_mime = mime.trim();
        if !state.source_buffers.contains_key(&sb_id) {
            let effective = if given_mime.is_empty() {
                "video/mp4"
            } else {
                given_mime
            };
            if let Err(e) = self.add_source_buffer_locked(&mut state, sb_id, effective) {
                return Err(self.fail_locked(&mut state, e));
            }
        } else if !given_mime.is_empty() {
            if !is_type_supported(given_mime) {
                let msg = format!("unsupported MIME type: {given_mime}");
                return Err(self.fail_locked(&mut state, msg));
            }
            if let Some(sb) = state.source_buffers.get_mut(&sb_id) {
                sb.mime = given_mime.to_string();
            }
            if mime_is_encrypted(given_mime) {
                state.encrypted = true;
            }
        }
        if data.is_empty() {
            return Ok(());
        }
        let path = state
            .source_buffers
            .get(&sb_id)
            .map(|sb| sb.path.clone())
            .unwrap_or_default();
        if path.is_empty() {
            return Err(self.fail_locked(&mut state, "source buffer has no backing file"));
        }
        let write_res = (|| -> std::io::Result<()> {
            let mut file = OpenOptions::new().create(true).append(true).open(&path)?;
            file.write_all(data)?;
            file.flush()?;
            Ok(())
        })();
        if let Err(e) = write_res {
            let msg = format!("could not write MSE temp file {path}: {e}");
            return Err(self.fail_locked(&mut state, msg));
        }
        if let Some(sb) = state.source_buffers.get_mut(&sb_id) {
            sb.bytes_written = sb.bytes_written.saturating_add(data.len() as u64);
            sb.chunks = sb.chunks.saturating_add(1);
        }
        state.decoding = true;
        if state.encrypted {
            // New ciphertext arrived: re-decrypt and reprobe immediately so the
            // decrypted temp path is current before the Flutter player reopens.
            self.probe_now_locked(&mut state);
        } else {
            self.maybe_probe_locked(&mut state);
        }
        Ok(())
    }

    /// Add/replace an external content key for this session. The media is
    /// marked encrypted, and if chunks are already buffered the CENC decrypt /
    /// repackage path runs immediately. Returns a clear error when the key does
    /// not decrypt the buffered stream.
    pub fn add_key(&self, kid_hex: &str, key_hex: &str) -> Result<(), String> {
        let key = MediaDrmKey::parse(kid_hex, key_hex)?;
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        state.encrypted = true;
        if let Some(existing) = state.keys.iter_mut().find(|k| k.kid == key.kid) {
            *existing = key;
        } else {
            state.keys.push(key);
        }
        state.decrypted_path = None;
        state.decrypt_sig = None;
        state.decrypt_error = None;
        state.last_probe = None;
        self.probe_now_locked(&mut state);
        if let Some(err) = state.decrypt_error.clone() {
            return Err(err);
        }
        Ok(())
    }

    pub fn is_encrypted(&self) -> bool {
        self.lock_state().encrypted
    }

    pub fn key_count(&self) -> usize {
        self.lock_state().keys.len()
    }

    fn ensure_decrypted_locked(&self, state: &mut MseSessionState) {
        if !state.encrypted {
            return;
        }
        let Some(main_id) = state.main_buffer else {
            return;
        };
        let (raw_path, bytes, chunks) = match state.source_buffers.get(&main_id) {
            Some(sb) if sb.bytes_written > 0 && !sb.path.is_empty() => {
                (sb.path.clone(), sb.bytes_written, sb.chunks)
            }
            _ => return,
        };
        // Init-only fMP4 chunks (moov/mvex without moof/mdat) have no samples
        // to decrypt yet; wait for the first media fragment.
        if !file_has_media_boxes(&raw_path) {
            state.decrypted_path = None;
            return;
        }
        let keys_sig = state
            .keys
            .iter()
            .map(|k| format!("{}={}", k.kid, k.key))
            .collect::<Vec<_>>()
            .join(",");
        let sig = format!("{main_id}:{bytes}:{chunks}:{keys_sig}");
        if state.decrypt_sig.as_deref() == Some(sig.as_str()) {
            return;
        }
        state.decrypt_sig = Some(sig);
        state.decrypt_error = None;
        let output = state
            .dir
            .join(format!("decrypted-{main_id}.mp4"))
            .to_string_lossy()
            .to_string();
        let _ = fs::remove_file(&output);
        if state.keys.is_empty() {
            state.decrypted_path = None;
            state.decrypt_error = Some("encrypted media requires a content key (add_key)".into());
            state.decoding = false;
            return;
        }
        match decrypt_cenc_file(&raw_path, &output, &state.keys) {
            Ok(()) => {
                state.decrypted_path = Some(output);
                state.decrypt_error = None;
            }
            Err(e) => {
                let _ = fs::remove_file(&output);
                state.decrypted_path = None;
                state.decrypt_error = Some(e);
                state.decoding = false;
            }
        }
    }

    fn probe_now_locked(&self, state: &mut MseSessionState) {
        if state.ready_state == "closed" {
            return;
        }
        let Some(main_id) = state.main_buffer else {
            return;
        };
        let raw_path = match state.source_buffers.get(&main_id) {
            Some(sb) if sb.bytes_written > 0 && !sb.path.is_empty() => sb.path.clone(),
            _ => return,
        };
        let path = if state.encrypted {
            self.ensure_decrypted_locked(state);
            match state.decrypted_path.clone() {
                Some(p) if !p.is_empty() => p,
                _ => {
                    state.last_probe = Some(Instant::now());
                    return;
                }
            }
        } else {
            raw_path
        };
        state.last_probe = Some(Instant::now());
        if let Some(info) = probe_media_info(&path) {
            if info.duration_ms.is_finite() && info.duration_ms > 0.0 {
                state.probed_duration_ms = info.duration_ms;
            }
            if info.width > 0 {
                state.width = info.width;
            }
            if info.height > 0 {
                state.height = info.height;
            }
            if state.probed_duration_ms > 0.0 || info.width > 0 {
                state.decoding = true;
            }
        }
    }

    fn maybe_probe_locked(&self, state: &mut MseSessionState) {
        if state.ready_state == "closed" {
            return;
        }
        let stale = state
            .last_probe
            .map(|t| t.elapsed() >= Duration::from_millis(150))
            .unwrap_or(true);
        if state.probed_duration_ms > 0.0 && !stale {
            return;
        }
        self.probe_now_locked(state);
    }

    pub fn set_duration(&self, seconds: f64) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if !seconds.is_finite() || seconds < 0.0 {
            return Err(self.fail_locked(&mut state, "MediaSource duration must be non-negative"));
        }
        state.declared_duration_ms = Some(seconds * 1000.0);
        Ok(())
    }

    pub fn remove_range(
        &self,
        source_buffer_id: u32,
        start_sec: f64,
        end_sec: f64,
    ) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if state.ready_state == "ended" {
            return Err(self.fail_locked(&mut state, "MediaSource has ended"));
        }
        if !start_sec.is_finite() || !end_sec.is_finite() || start_sec < 0.0 || end_sec < start_sec {
            return Err(self.fail_locked(&mut state, "invalid remove range"));
        }
        if source_buffer_id != 0 && !state.source_buffers.contains_key(&source_buffer_id) {
            let msg = format!("source buffer {source_buffer_id} not found");
            return Err(self.fail_locked(&mut state, msg));
        }
        if end_sec > start_sec {
            state.removed_ranges.push((start_sec, end_sec));
        }
        Ok(())
    }

    pub fn abort(&self, source_buffer_id: u32) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if source_buffer_id != 0 && !state.source_buffers.contains_key(&source_buffer_id) {
            let msg = format!("source buffer {source_buffer_id} not found");
            return Err(self.fail_locked(&mut state, msg));
        }
        // Appends are synchronous and committed per chunk; abort simply resets
        // any pending error state for the buffer.
        Ok(())
    }

    pub fn change_type(&self, source_buffer_id: u32, mime: &str) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if state.ready_state == "ended" {
            return Err(self.fail_locked(&mut state, "MediaSource has ended"));
        }
        let mime = mime.trim();
        if mime.is_empty() || !is_type_supported(mime) {
            return Err(self.fail_locked(&mut state, format!("unsupported MIME type: {mime}")));
        }
        let Some(sb) = state.source_buffers.get_mut(&source_buffer_id) else {
            let msg = format!("source buffer {source_buffer_id} not found");
            return Err(self.fail_locked(&mut state, msg));
        };
        sb.mime = mime.to_string();
        if mime_is_encrypted(mime) {
            state.encrypted = true;
        }
        Ok(())
    }

    pub fn end_of_stream(&self, error: Option<&str>) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Err(self.fail_locked(&mut state, "MediaSource is closed"));
        }
        if state.ready_state != "open" {
            return Err(self.fail_locked(&mut state, "MediaSource is not open"));
        }
        let error = error.map(|e| e.trim()).filter(|e| !e.is_empty());
        if let Some(err) = error {
            if err != "network" && err != "decode" {
                let msg = format!("invalid endOfStream error: {err}");
                return Err(self.fail_locked(&mut state, msg));
            }
        }
        self.probe_now_locked(&mut state);
        if let Some(err) = error {
            state.error = Some(err.to_string());
        }
        state.ready_state = "ended".into();
        Ok(())
    }

    pub fn close(&self) -> Result<(), String> {
        let mut state = self.lock_state();
        if state.ready_state == "closed" {
            return Ok(());
        }
        state.ready_state = "closed".into();
        state.decoding = false;
        state.main_buffer = None;
        state.removed_ranges.clear();
        state.encrypted = false;
        state.keys.clear();
        state.decrypted_path = None;
        state.decrypt_sig = None;
        state.decrypt_error = None;
        for sb in state.source_buffers.values_mut() {
            sb.path.clear();
            sb.bytes_written = 0;
            sb.chunks = 0;
            sb.removed = true;
        }
        state.source_buffers.clear();
        let dir = state.dir.clone();
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    pub fn source_path(&self) -> Option<String> {
        let state = self.lock_state();
        if state.ready_state == "closed" {
            return None;
        }
        let path = state.temp_path();
        if path.is_empty() {
            None
        } else {
            Some(path)
        }
    }

    pub fn source_buffer_path(&self, source_buffer_id: u32) -> Option<String> {
        let state = self.lock_state();
        if state.ready_state == "closed" {
            return None;
        }
        state
            .source_buffers
            .get(&source_buffer_id)
            .map(|sb| sb.path.clone())
            .filter(|p| !p.is_empty())
    }

    pub fn ready_state(&self) -> String {
        self.lock_state().ready_state.clone()
    }

    pub fn duration_ms(&self) -> f64 {
        let mut state = self.lock_state();
        self.maybe_probe_locked(&mut state);
        state.duration_ms()
    }

    pub fn error(&self) -> Option<String> {
        let state = self.lock_state();
        state.error.clone().or_else(|| state.decrypt_error.clone())
    }

    pub fn state_json(&self) -> String {
        let mut state = self.lock_state();
        self.maybe_probe_locked(&mut state);
        let duration_ms = state.duration_ms();
        let duration_sec = duration_ms / 1000.0;
        let temp_path = state.temp_path();
        let raw_temp_path = state.raw_temp_path();
        let decoding = state.decoding && !temp_path.is_empty();
        let effective_error = state.error.clone().or_else(|| state.decrypt_error.clone());
        let error_json = match &effective_error {
            Some(e) => format!("\"{}\"", crate::json::escape(e)),
            None => "null".into(),
        };
        let buffered = compute_buffered_ranges(duration_sec, &state.removed_ranges);
        let buffered_json = buffered
            .iter()
            .map(|(a, b)| {
                format!(
                    "[{},{}]",
                    mse_json_number(*a),
                    mse_json_number(*b)
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        let sb_json = state
            .source_buffers
            .values()
            .map(|sb| {
                format!(
                    "{{\"id\":{},\"mime\":\"{}\",\"path\":\"{}\",\"bytes\":{},\"chunks\":{},\"removed\":{},\"updating\":false}}",
                    sb.id,
                    crate::json::escape(&sb.mime),
                    crate::json::escape(&sb.path),
                    sb.bytes_written,
                    sb.chunks,
                    sb.removed
                )
            })
            .collect::<Vec<_>>()
            .join(",");
        let total_bytes: u64 = state.source_buffers.values().map(|s| s.bytes_written).sum();
        let total_chunks: u64 = state.source_buffers.values().map(|s| s.chunks).sum();
        let closed = state.ready_state == "closed";
        let ended = state.ready_state == "ended";
        format!(
            "{{\"id\":{},\"readyState\":\"{}\",\"duration\":{},\"durationMs\":{},\"error\":{},\"tempPath\":\"{}\",\"rawTempPath\":\"{}\",\"encrypted\":{},\"keyCount\":{},\"decrypted\":{},\"decoding\":{},\"width\":{},\"height\":{},\"bytesWritten\":{},\"chunks\":{},\"buffered\":[{}],\"sourceBuffers\":[{}],\"ended\":{},\"closed\":{}}}",
            self.id,
            crate::json::escape(&state.ready_state),
            mse_json_number(duration_sec),
            mse_json_number(duration_ms),
            error_json,
            crate::json::escape(&temp_path),
            crate::json::escape(&raw_temp_path),
            state.encrypted,
            state.keys.len(),
            state.decrypted_path.is_some(),
            decoding,
            state.width,
            state.height,
            total_bytes,
            total_chunks,
            buffered_json,
            sb_json,
            ended,
            closed
        )
    }
}

impl Drop for MseSession {
    fn drop(&mut self) {
        if let Ok(state) = self.state.lock() {
            let dir = state.dir.clone();
            let _ = fs::remove_dir_all(dir);
        }
    }
}

fn container_extension(mime: &str) -> &'static str {
    let lower = mime.to_ascii_lowercase();
    let base = lower.split(';').next().unwrap_or("").trim().to_string();
    if base.contains("webm") {
        "webm"
    } else if base.contains("matroska") {
        "mkv"
    } else if base.contains("mp2t") || base.contains("mpegts") {
        "ts"
    } else if base.contains("mpeg") || base.contains("mp3") {
        "mp3"
    } else if base == "audio/aac" || base.ends_with("/aac") {
        "aac"
    } else if base.contains("ogg") {
        "ogg"
    } else {
        "mp4"
    }
}

fn codec_family(codec: &str) -> Option<&'static str> {
    let c = codec.trim().to_ascii_lowercase();
    if c.starts_with("avc1") || c.starts_with("avc3") {
        Some("avc")
    } else if c.starts_with("hev1")
        || c.starts_with("hvc1")
        || c.starts_with("dvh1")
        || c.starts_with("dvhe")
    {
        Some("hevc")
    } else if c.starts_with("vp8") {
        Some("vp8")
    } else if c.starts_with("vp9") || c.starts_with("vp09") {
        Some("vp9")
    } else if c.starts_with("av01") {
        Some("av1")
    } else if c.starts_with("mp4a") {
        Some("mp4a")
    } else if c.starts_with("opus") {
        Some("opus")
    } else if c.starts_with("vorbis") {
        Some("vorbis")
    } else if c.starts_with("flac") {
        Some("flac")
    } else if c.starts_with("mp3") {
        Some("mp3")
    } else if c == "ac-3" || c.starts_with("ac-3.") {
        Some("ac3")
    } else if c == "ec-3" || c.starts_with("ec-3.") {
        Some("eac3")
    } else if c.starts_with("alac") {
        Some("alac")
    } else if c.starts_with("dtsc")
        || c.starts_with("dtse")
        || c.starts_with("dtsh")
        || c.starts_with("dtsl")
    {
        Some("dts")
    } else {
        None
    }
}

fn codec_decoder_names(family: &str) -> &'static [&'static str] {
    match family {
        "avc" => &["h264"],
        "hevc" => &["hevc"],
        "vp8" => &["vp8"],
        "vp9" => &["vp9", "libvpx-vp9"],
        "av1" => &["libdav1d", "av1", "libaom-av1"],
        "mp4a" => &["aac"],
        "opus" => &["opus", "libopus"],
        "vorbis" => &["vorbis", "libvorbis"],
        "flac" => &["flac"],
        "mp3" => &["mp3", "mp3float"],
        "ac3" => &["ac3"],
        "eac3" => &["eac3"],
        "alac" => &["alac"],
        "dts" => &["dts"],
        _ => &[],
    }
}

fn ffmpeg_decoder_names() -> Option<HashSet<String>> {
    static DECODERS: OnceLock<Option<HashSet<String>>> = OnceLock::new();
    DECODERS
        .get_or_init(|| {
            let out = Command::new("ffmpeg")
                .args(["-hide_banner", "-decoders"])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .ok()?;
            if !out.status.success() {
                return None;
            }
            let mut set = HashSet::new();
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                let mut parts = line.split_whitespace();
                let Some(flags) = parts.next() else { continue };
                let Some(name) = parts.next() else { continue };
                if flags.len() == 6 && !flags.starts_with('-') {
                    set.insert(name.to_ascii_lowercase());
                }
            }
            Some(set)
        })
        .clone()
}

fn ffmpeg_demuxer_names() -> Option<HashSet<String>> {
    static DEMUXERS: OnceLock<Option<HashSet<String>>> = OnceLock::new();
    DEMUXERS
        .get_or_init(|| {
            let out = Command::new("ffmpeg")
                .args(["-hide_banner", "-demuxers"])
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .ok()?;
            if !out.status.success() {
                return None;
            }
            let mut set = HashSet::new();
            let mut in_table = false;
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                if line.trim() == "---" {
                    in_table = true;
                    continue;
                }
                if !in_table {
                    continue;
                }
                let mut parts = line.split_whitespace();
                let Some(_flags) = parts.next() else { continue };
                let Some(names) = parts.next() else { continue };
                for name in names.split(',') {
                    let name = name.trim().to_ascii_lowercase();
                    if !name.is_empty() {
                        set.insert(name);
                    }
                }
            }
            Some(set)
        })
        .clone()
}

fn decoder_available(decoders: &Option<HashSet<String>>, family: &str) -> bool {
    let Some(set) = decoders else {
        return false;
    };
    codec_decoder_names(family)
        .iter()
        .any(|name| set.contains(*name))
}

/// Honest codec/container/DRM capability matrix. Video/audio/container support
/// is probed from the installed FFmpeg (`-decoders` / `-demuxers`); DRM support
/// is limited to software CENC/external-key decryption because no platform CDM
/// is bundled with the engine.
pub fn codec_capabilities_json() -> String {
    let decoders = ffmpeg_decoder_names();
    let demuxers = ffmpeg_demuxer_names();
    let ffmpeg_available = decoders.is_some();
    let has_demuxer = |names: &[&str]| -> bool {
        demuxers
            .as_ref()
            .map(|set| names.iter().any(|n| set.contains(*n)))
            .unwrap_or(false)
    };
    let mp4 = has_demuxer(&["mov", "mp4", "m4a", "3gp"]);
    let webm = has_demuxer(&["webm", "matroska"]);
    let mkv = has_demuxer(&["matroska"]);
    let hls = has_demuxer(&["hls"]);
    let dash = has_demuxer(&["dash"]);
    format!(
        "{{\"backend\":\"ffmpeg\",\"ffmpegAvailable\":{},\"video\":{{\"h264\":{},\"hevc\":{},\"vp8\":{},\"vp9\":{},\"av1\":{}}},\"audio\":{{\"aac\":{},\"opus\":{},\"mp3\":{},\"ac3\":{},\"eac3\":{},\"flac\":{}}},\"containers\":{{\"mp4\":{},\"webm\":{},\"mkv\":{},\"hls\":{},\"dash\":{}}},\"drm\":{{\"widevine\":{{\"available\":{},\"mode\":\"external_keys\",\"externalKeys\":true,\"decrypt\":{},\"platformCdm\":false,\"softwareCdm\":{},\"notes\":\"WVD L3 software CDM pipeline + CENC external-key decrypt\"}},\"fairplay\":{{\"available\":{},\"mode\":\"external_keys\",\"externalKeys\":true,\"decrypt\":{},\"platformCdm\":false,\"softwareCdm\":false,\"notes\":\"external keys only; no FairPlay platform CDM\"}},\"playready\":{{\"available\":{},\"mode\":\"external_keys\",\"externalKeys\":true,\"decrypt\":{},\"platformCdm\":false,\"softwareCdm\":false,\"notes\":\"external keys only; no PlayReady platform CDM\"}}}},\"platformCdm\":{{\"available\":false,\"systems\":[],\"note\":\"no platform CDM integration; external content keys are required\"}},\"supportsEncryptedMse\":{},\"notes\":\"software FFmpeg backend; encrypted MSE requires external content keys\"}}",
        ffmpeg_available,
        decoder_available(&decoders, "avc"),
        decoder_available(&decoders, "hevc"),
        decoder_available(&decoders, "vp8"),
        decoder_available(&decoders, "vp9"),
        decoder_available(&decoders, "av1"),
        decoder_available(&decoders, "mp4a"),
        decoder_available(&decoders, "opus"),
        decoder_available(&decoders, "mp3"),
        decoder_available(&decoders, "ac3"),
        decoder_available(&decoders, "eac3"),
        decoder_available(&decoders, "flac"),
        mp4,
        webm,
        mkv,
        hls,
        dash,
        ffmpeg_available,
        ffmpeg_available && mp4,
        ffmpeg_available,
        ffmpeg_available && mp4,
        ffmpeg_available && mp4,
        ffmpeg_available && mp4,
        ffmpeg_available && mp4,
        ffmpeg_available,
    )
}

/// Probe a MIME/codec string against FFmpeg's decoder table (mirrors the JS
/// `MediaSource.isTypeSupported` container rules).
pub fn is_type_supported(mime: &str) -> bool {
    let raw = mime.trim();
    if raw.is_empty() {
        return false;
    }
    let mut parts = raw.split(';');
    let base = parts.next().unwrap_or("").trim().to_ascii_lowercase();
    let container_ok = matches!(
        base.as_str(),
        "video/mp4"
            | "audio/mp4"
            | "video/webm"
            | "audio/webm"
            | "video/mp2t"
            | "audio/mpeg"
            | "audio/aac"
            | "video/x-matroska"
            | "audio/mp3"
            | "video/mp3"
            | "audio/ogg"
            | "video/ogg"
    );
    if !container_ok {
        return false;
    }
    let mut codecs: Option<Vec<String>> = None;
    for part in parts {
        let p = part.trim();
        let Some((key, val)) = p.split_once('=') else {
            continue;
        };
        if !key.trim().eq_ignore_ascii_case("codecs") {
            continue;
        }
        let mut v = val.trim();
        if v.len() >= 2
            && ((v.starts_with('"') && v.ends_with('"'))
                || (v.starts_with('\'') && v.ends_with('\'')))
        {
            v = &v[1..v.len() - 1];
        }
        let list: Vec<String> = v
            .split(',')
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        if list.is_empty() {
            return false;
        }
        codecs = Some(list);
    }
    let Some(list) = codecs else {
        return true;
    };
    let decoders = ffmpeg_decoder_names();
    for codec in &list {
        let Some(family) = codec_family(codec) else {
            return false;
        };
        if base.ends_with("webm")
            && matches!(family, "avc" | "hevc" | "mp4a" | "ac3" | "eac3" | "alac" | "dts")
        {
            return false;
        }
        if base.ends_with("mp4") && matches!(family, "vp8" | "vp9" | "vorbis") {
            return false;
        }
        if let Some(set) = &decoders {
            let candidates = codec_decoder_names(family);
            if !candidates.iter().any(|n| set.contains(*n)) {
                return false;
            }
        }
    }
    true
}

struct MediaProbeInfo {
    duration_ms: f64,
    width: u32,
    height: u32,
}

fn probe_media_info(path: &str) -> Option<MediaProbeInfo> {
    let out = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_entries",
            "format=duration:stream=width,height",
            "-of",
            "default=nw=1:nk=0",
            path,
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let mut info = MediaProbeInfo {
        duration_ms: 0.0,
        width: 0,
        height: 0,
    };
    let mut saw = false;
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        match key.trim() {
            "duration" => {
                if let Ok(sec) = value.trim().parse::<f64>() {
                    if sec.is_finite() && sec > 0.0 {
                        info.duration_ms = sec * 1000.0;
                        saw = true;
                    }
                }
            }
            "width" => {
                if let Ok(w) = value.trim().parse::<u32>() {
                    info.width = w;
                    saw = true;
                }
            }
            "height" => {
                if let Ok(h) = value.trim().parse::<u32>() {
                    info.height = h;
                    saw = true;
                }
            }
            _ => {}
        }
    }
    if saw {
        Some(info)
    } else {
        None
    }
}

fn compute_buffered_ranges(duration_sec: f64, removed: &[(f64, f64)]) -> Vec<(f64, f64)> {
    if !(duration_sec.is_finite() && duration_sec > 0.0) {
        return Vec::new();
    }
    let mut ranges = vec![(0.0, duration_sec)];
    for &(rs, re) in removed {
        let rs = rs.max(0.0);
        let re = re.min(duration_sec);
        if re <= rs {
            continue;
        }
        let mut next = Vec::new();
        for (a, b) in ranges {
            if re <= a || rs >= b {
                next.push((a, b));
                continue;
            }
            if rs > a {
                next.push((a, rs));
            }
            if re < b {
                next.push((re, b));
            }
        }
        ranges = next;
    }
    ranges
}

fn mse_lookup_session(session_id: u64) -> Option<Arc<MseSession>> {
    mse_sessions()
        .lock()
        .ok()
        .and_then(|map| map.get(&session_id).cloned())
}

fn decode_hex_bytes(hex: &str) -> Result<Vec<u8>, String> {
    let clean = hex.trim();
    if clean.len() % 2 != 0 {
        return Err("hex payload has odd length".into());
    }
    let bytes = clean.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let hex_val = |b: u8| -> Option<u8> {
        match b {
            b'0'..=b'9' => Some(b - b'0'),
            b'a'..=b'f' => Some(b - b'a' + 10),
            b'A'..=b'F' => Some(b - b'A' + 10),
            _ => None,
        }
    };
    let mut i = 0;
    while i + 1 < bytes.len() {
        let hi = hex_val(bytes[i]).ok_or_else(|| "invalid hex character in MSE payload".to_string())?;
        let lo = hex_val(bytes[i + 1]).ok_or_else(|| "invalid hex character in MSE payload".to_string())?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

#[no_mangle]
pub extern "C" fn mse_session_new() -> u64 {
    match MseSession::new() {
        Ok(session) => {
            let id = session.id();
            let session = Arc::new(session);
            match mse_sessions().lock() {
                Ok(mut map) => {
                    map.insert(id, session);
                    id
                }
                Err(_) => {
                    set_mse_error("MSE session registry is poisoned");
                    0
                }
            }
        }
        Err(e) => {
            set_mse_error(e);
            0
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_add_source_buffer(
    session_id: u64,
    source_buffer_id: u32,
    mime: *const c_char,
) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    let mime = unsafe { cstr_arg(mime) }.unwrap_or("");
    match session.add_source_buffer(source_buffer_id, mime) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_append_chunk(
    session_id: u64,
    source_buffer_id: u32,
    mime: *const c_char,
    data: *const u8,
    data_len: u64,
) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    let mime = unsafe { cstr_arg(mime) }.unwrap_or("");
    let slice: &[u8] = if data_len == 0 {
        &[]
    } else {
        let Ok(len) = usize::try_from(data_len) else {
            set_mse_error("MSE chunk length is too large");
            return -1;
        };
        if data.is_null() {
            set_mse_error("MSE chunk data is null");
            return -1;
        }
        unsafe { std::slice::from_raw_parts(data, len) }
    };
    match session.append_chunk(source_buffer_id, mime, slice) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_append_hex(
    session_id: u64,
    source_buffer_id: u32,
    mime: *const c_char,
    data_hex: *const c_char,
) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    let mime = unsafe { cstr_arg(mime) }.unwrap_or("");
    let Some(hex) = (unsafe { cstr_arg(data_hex) }) else {
        set_mse_error("invalid MSE hex payload");
        return -1;
    };
    match decode_hex_bytes(hex).and_then(|bytes| session.append_chunk(source_buffer_id, mime, &bytes)) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_remove_range(
    session_id: u64,
    source_buffer_id: u32,
    start_sec: f64,
    end_sec: f64,
) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    match session.remove_range(source_buffer_id, start_sec, end_sec) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_abort(session_id: u64, source_buffer_id: u32) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    match session.abort(source_buffer_id) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_change_type(
    session_id: u64,
    source_buffer_id: u32,
    mime: *const c_char,
) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    let mime = unsafe { cstr_arg(mime) }.unwrap_or("");
    match session.change_type(source_buffer_id, mime) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_end_of_stream(session_id: u64, error: *const c_char) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    let error = unsafe { cstr_arg(error) }
        .map(|s| s.trim())
        .filter(|s| !s.is_empty());
    match session.end_of_stream(error) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_close(session_id: u64) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    match session.close() {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_set_duration(session_id: u64, seconds: f64) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    match session.set_duration(seconds) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_session_state(session_id: u64) -> *mut c_char {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return std::ptr::null_mut();
    };
    to_c_string(session.state_json())
}

#[no_mangle]
pub extern "C" fn mse_session_state_json(session_id: u64) -> *mut c_char {
    mse_session_state(session_id)
}

#[no_mangle]
pub extern "C" fn mse_source_path(session_id: u64) -> *mut c_char {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return std::ptr::null_mut();
    };
    to_c_string(session.source_path().unwrap_or_default())
}

#[no_mangle]
pub extern "C" fn mse_session_source_path(session_id: u64) -> *mut c_char {
    mse_source_path(session_id)
}

#[no_mangle]
pub extern "C" fn mse_source_buffer_path(session_id: u64, source_buffer_id: u32) -> *mut c_char {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return std::ptr::null_mut();
    };
    to_c_string(
        session
            .source_buffer_path(source_buffer_id)
            .unwrap_or_default(),
    )
}

#[no_mangle]
pub extern "C" fn mse_session_last_error() -> *mut c_char {
    to_c_string(mse_error())
}

#[no_mangle]
pub extern "C" fn mse_last_error() -> *mut c_char {
    mse_session_last_error()
}

#[no_mangle]
pub extern "C" fn mse_free_string(p: *mut c_char) {
    if !p.is_null() {
        unsafe {
            let _ = CString::from_raw(p);
        }
    }
}

#[no_mangle]
pub extern "C" fn mse_is_type_supported(mime: *const c_char) -> i32 {
    let Some(mime) = (unsafe { cstr_arg(mime) }) else {
        return 0;
    };
    if is_type_supported(mime) {
        1
    } else {
        0
    }
}

/// Add/replace an external content key for an encrypted MSE session.
/// `kid_hex` and `key_hex` must each be 16 bytes of hex (optional 0x prefix).
/// Returns 0 on success, -1 on validation/decryption failure (see
/// `mse_session_last_error`).
#[no_mangle]
pub extern "C" fn mse_session_add_key(
    session_id: u64,
    kid_hex: *const c_char,
    key_hex: *const c_char,
) -> i32 {
    let Some(session) = mse_lookup_session(session_id) else {
        set_mse_error(format!("MSE session {session_id} not found"));
        return -1;
    };
    let Some(kid_hex) = (unsafe { cstr_arg(kid_hex) }) else {
        set_mse_error("invalid key id: null or non-UTF8 string");
        return -1;
    };
    let Some(key_hex) = (unsafe { cstr_arg(key_hex) }) else {
        set_mse_error("invalid content key: null or non-UTF8 string");
        return -1;
    };
    match session.add_key(kid_hex, key_hex) {
        Ok(()) => 0,
        Err(e) => {
            set_mse_error(e);
            -1
        }
    }
}

/// Alias exported for the Flutter `MsePlayerController.addKey` bridge.
#[no_mangle]
pub extern "C" fn media_mse_add_key(
    session_id: u64,
    kid_hex: *const c_char,
    key_hex: *const c_char,
) -> i32 {
    mse_session_add_key(session_id, kid_hex, key_hex)
}

/// Codec/container/DRM capability matrix as a newly allocated JSON string
/// (free with `media_codec_capabilities_free_string` or `mse_free_string`).
#[no_mangle]
pub extern "C" fn media_codec_capabilities_json() -> *mut c_char {
    to_c_string(codec_capabilities_json())
}

#[no_mangle]
pub extern "C" fn media_codec_capabilities_free_string(p: *mut c_char) {
    if !p.is_null() {
        unsafe {
            let _ = CString::from_raw(p);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    // FFmpeg tests are slow on emulated/PRoot hosts; running them in parallel
    // starves each subprocess and makes frame/audio deadlines flaky.
    static FFMPEG_TEST_LOCK: Mutex<()> = Mutex::new(());

    fn ffmpeg_test_guard() -> std::sync::MutexGuard<'static, ()> {
        FFMPEG_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn wait_for_file_size(path: &PathBuf, min_len: u64, timeout_ms: u64) {
        let deadline = Instant::now() + Duration::from_millis(timeout_ms);
        while Instant::now() < deadline {
            if std::fs::metadata(path).map(|m| m.len() >= min_len).unwrap_or(false) {
                return;
            }
            thread::sleep(Duration::from_millis(50));
        }
    }

    fn have_ffmpeg() -> bool {
        Command::new("ffmpeg")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }

    fn make_clip(path: &PathBuf) {
        make_clip_secs(path, 4);
    }

    fn make_clip_secs(path: &PathBuf, secs: u32) {
        let dur = format!("duration={secs}");
        let status = Command::new("ffmpeg")
            .args([
                "-v", "error", "-y", "-f", "lavfi", "-i",
                &format!("testsrc2=size=160x90:rate=15:{dur}"), "-f", "lavfi", "-i",
                &format!("sine=frequency=440:{dur}"), "-c:v", "libx264", "-preset", "ultrafast",
                "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k", "-shortest",
                path.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .status()
            .expect("spawn ffmpeg");
        assert!(status.success(), "failed to generate test clip");
    }

    #[test]
    fn audio_pipeline_streams_pcm_to_sink() {
        let _ffmpeg_guard = ffmpeg_test_guard();
        if !have_ffmpeg() {
            eprintln!("ffmpeg not available; skipping audio test");
            return;
        }
        let path = std::env::temp_dir().join("rb_engine_audio_test.mp4");
        make_clip(&path);
        let sink_out = std::env::temp_dir().join("rb_engine_audio_sink.pcm");
        let _ = std::fs::remove_file(&sink_out);
        std::env::set_var("AUDIO_SINK_BIN", "tee");
        std::env::set_var("AUDIO_SINK_ARGS", sink_out.to_str().unwrap());

        let player = Player::open(path.to_str().unwrap(), 160, 90).expect("open player");
        player.play();
        // ffmpeg startup can be slow on emulated / PRoot hosts; give it time to
        // decode and flush PCM into the sink before pausing.
        thread::sleep(Duration::from_millis(3500));
        player.pause();
        thread::sleep(Duration::from_millis(250));

        let len = std::fs::metadata(&sink_out).map(|m| m.len()).unwrap_or(0);
        std::env::remove_var("AUDIO_SINK_BIN");
        std::env::remove_var("AUDIO_SINK_ARGS");
        assert!(len > 30_000, "expected PCM bytes at sink, got {len}");
        let bytes = std::fs::read(&sink_out).unwrap_or_default();
        assert!(bytes.iter().any(|&b| b != 0), "PCM stream is all zeros");
        let _ = std::fs::remove_file(&sink_out);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn player_decodes_ffmpeg_frames_and_controls_state() {
        let _ffmpeg_guard = ffmpeg_test_guard();
        if !have_ffmpeg() {
            eprintln!("ffmpeg not available; skipping media test");
            return;
        }
        let path = std::env::temp_dir().join("rb_engine_test_clip.mp4");
        make_clip(&path);
        let player = Player::open(path.to_str().unwrap(), 160, 90).expect("open player");
        assert!(player.duration_ms > 1500.0, "duration={}", player.duration_ms);
        assert!(!player.is_playing());

        let initial = player.frame_view();
        assert_eq!(initial.width, 160);
        assert_eq!(initial.height, 90);
        assert_eq!(initial.len, 160 * 90 * 4);

        player.play();
        assert!(player.is_playing());
        // Wait for frames to arrive (up to ~10s on slow emulated hosts under
        // parallel test load).
        let mut got = false;
        for _ in 0..200 {
            thread::sleep(Duration::from_millis(50));
            if player.frame_view().serial > 0 {
                got = true;
                break;
            }
        }
        assert!(got, "no frames decoded in time");
        let view = player.frame_view();
        assert!(view.pts_ms >= 0.0, "pts={}", view.pts_ms);
        assert!(view.len == 160 * 90 * 4);
        // Frame must not be all zeros (testsrc2 has colour bars).
        let bytes = unsafe { std::slice::from_raw_parts(view.ptr, view.len) };
        assert!(bytes.iter().any(|&b| b != 0), "decoded frame is blank");

        player.pause();
        assert!(!player.is_playing());
        let paused_pts = player.position_ms();
        thread::sleep(Duration::from_millis(200));
        assert!((player.position_ms() - paused_pts).abs() < 50.0);

        player.seek(500.0);
        player.play();
        let mut after_seek = 0.0;
        for _ in 0..160 {
            thread::sleep(Duration::from_millis(25));
            after_seek = player.position_ms();
            if after_seek >= 450.0 {
                break;
            }
        }
        assert!(after_seek >= 450.0, "seek did not take effect: {}", after_seek);

        player.set_rate(2.0);
        let mut advanced = false;
        for _ in 0..80 {
            thread::sleep(Duration::from_millis(50));
            if player.position_ms() > after_seek + 100.0 {
                advanced = true;
                break;
            }
        }
        assert!(advanced, "position did not advance after set_rate: {}", player.position_ms());

        player.close();
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn player_records_clip_and_reports_errors() {
        let _ffmpeg_guard = ffmpeg_test_guard();
        if !have_ffmpeg() {
            eprintln!("ffmpeg not available; skipping recording test");
            return;
        }
        let clip = std::env::temp_dir().join("rb_engine_recording_src.mp4");
        let out = std::env::temp_dir().join("rb_engine_recording_out.mp4");
        make_clip_secs(&clip, 2);
        let _ = std::fs::remove_file(&out);

        let player = Player::open(clip.to_str().unwrap(), 160, 90).expect("open player");
        assert!(!player.is_recording());
        assert_eq!(player.source(), clip.to_str().unwrap());
        assert!(player.stop_recording().is_err(), "stop without start should error");

        // Invalid output paths.
        assert!(player.start_recording("").is_err());
        assert!(player.start_recording("   ").is_err());
        assert!(
            player.start_recording(std::env::temp_dir().to_str().unwrap()).is_err(),
            "directory output should be rejected"
        );
        assert!(!player.is_recording());

        player.start_recording(out.to_str().unwrap()).expect("start recording");
        assert!(player.is_recording());
        let second = player.start_recording(out.to_str().unwrap());
        assert!(second.is_err(), "second start while active should error");
        assert!(second.unwrap_err().contains("already active"));

        wait_for_file_size(&out, 1000, 6000);
        let saved = player
            .stop_recording()
            .expect("stop recording")
            .expect("saved path");
        assert_eq!(saved, out.to_str().unwrap());
        assert!(!player.is_recording());
        let len = std::fs::metadata(&out).expect("output exists").len();
        assert!(len > 500, "recorded output too small: {len}");
        assert!(player.stop_recording().is_err(), "stop twice should error");

        // Record again from a seeked position; closing the player must finalize it.
        let _ = std::fs::remove_file(&out);
        player.seek(1000.0);
        thread::sleep(Duration::from_millis(100));
        player.start_recording(out.to_str().unwrap()).expect("start second recording");
        assert!(player.is_recording());
        wait_for_file_size(&out, 1000, 6000);
        player.close();
        assert!(!player.is_recording(), "close should stop recording");
        let len2 = std::fs::metadata(&out).expect("output exists after close").len();
        assert!(len2 > 500, "recorded output after close too small: {len2}");
        assert!(player.start_recording(out.to_str().unwrap()).is_err());

        let _ = std::fs::remove_file(&out);

        // Session-based FFI used by the Flutter controller.
        let session_id = 0x5245_4300_0000_0001u64;
        let src = CString::new(clip.to_str().unwrap()).unwrap();
        let dst = CString::new(out.to_str().unwrap()).unwrap();

        assert_eq!(media_recording_is_active(session_id), 0);
        // Stop when nothing is active returns null and sets an error.
        let null = media_recording_stop(session_id);
        assert!(null.is_null());
        let err_ptr = media_recording_last_error();
        assert!(!err_ptr.is_null());
        let err = unsafe { CStr::from_ptr(err_ptr) }.to_str().unwrap().to_string();
        media_recording_free_string(err_ptr);
        assert!(err.contains("not recording"), "err={err}");

        assert_eq!(
            media_recording_start(session_id, src.as_ptr(), 0.0, dst.as_ptr()),
            0
        );
        assert_eq!(media_recording_is_active(session_id), 1);
        assert_eq!(
            media_recording_start(session_id, src.as_ptr(), 0.0, dst.as_ptr()),
            -1,
            "duplicate session start should fail"
        );
        wait_for_file_size(&out, 1000, 6000);
        let saved_ptr = media_recording_stop(session_id);
        assert!(!saved_ptr.is_null());
        let saved = unsafe { CStr::from_ptr(saved_ptr) }.to_str().unwrap().to_string();
        media_recording_free_string(saved_ptr);
        assert_eq!(saved, out.to_str().unwrap());
        assert_eq!(media_recording_is_active(session_id), 0);
        assert!(std::fs::metadata(&out).map(|m| m.len() > 500).unwrap_or(false));
        let _ = std::fs::remove_file(&out);
        let _ = std::fs::remove_file(&clip);
    }

    fn make_fragmented_clip(path: &PathBuf) {
        let status = Command::new("ffmpeg")
            .args([
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=160x90:rate=15:duration=2",
                "-f",
                "lavfi",
                "-i",
                "sine=frequency=440:duration=2",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-pix_fmt",
                "yuv420p",
                "-g",
                "15",
                "-keyint_min",
                "15",
                "-sc_threshold",
                "0",
                "-c:a",
                "aac",
                "-b:a",
                "64k",
                "-shortest",
                "-movflags",
                "frag_keyframe+empty_moov+default_base_moof",
                "-f",
                "mp4",
                path.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .status()
            .expect("spawn ffmpeg fragmented clip");
        assert!(status.success(), "failed to generate fragmented test clip");
    }

    fn split_fmp4(bytes: &[u8]) -> (Vec<u8>, Vec<Vec<u8>>) {
        let mut boxes: Vec<(usize, usize, [u8; 4])> = Vec::new();
        let mut off = 0usize;
        while off + 8 <= bytes.len() {
            let size = u32::from_be_bytes([
                bytes[off],
                bytes[off + 1],
                bytes[off + 2],
                bytes[off + 3],
            ]) as usize;
            let mut typ = [0u8; 4];
            typ.copy_from_slice(&bytes[off + 4..off + 8]);
            let box_size = if size == 0 { bytes.len() - off } else { size };
            if box_size < 8 || off + box_size > bytes.len() {
                break;
            }
            boxes.push((off, box_size, typ));
            off += box_size;
        }
        let Some(first_moof) = boxes.iter().position(|b| &b.2 == b"moof") else {
            return (Vec::new(), vec![bytes.to_vec()]);
        };
        let init_end = boxes[first_moof].0;
        let init = bytes[..init_end].to_vec();
        let mut segments = Vec::new();
        let mut i = first_moof;
        while i < boxes.len() {
            if &boxes[i].2 == b"moof" {
                let start = boxes[i].0;
                let mut j = i + 1;
                while j < boxes.len() && &boxes[j].2 != b"moof" {
                    j += 1;
                }
                let end = if j < boxes.len() {
                    boxes[j].0
                } else {
                    bytes.len()
                };
                segments.push(bytes[start..end].to_vec());
                i = j;
            } else {
                i += 1;
            }
        }
        (init, segments)
    }

    fn hex_encode(bytes: &[u8]) -> String {
        let mut out = String::with_capacity(bytes.len() * 2);
        for b in bytes {
            out.push_str(&format!("{:02x}", b));
        }
        out
    }

    fn take_mse_string(ptr: *mut c_char) -> String {
        if ptr.is_null() {
            return String::new();
        }
        let text = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap_or("").to_string();
        mse_free_string(ptr);
        text
    }

    #[test]
    fn mse_session_appends_fmp4_chunks_and_player_decodes_frames() {
        let _ffmpeg_guard = ffmpeg_test_guard();
        if !have_ffmpeg() {
            eprintln!("ffmpeg not available; skipping MSE backend test");
            return;
        }
        let path = std::env::temp_dir().join("rb_mse_backend_src.mp4");
        make_fragmented_clip(&path);
        let bytes = std::fs::read(&path).expect("read fragmented clip");
        let (init, segments) = split_fmp4(&bytes);
        assert!(!init.is_empty(), "expected fMP4 init segment");
        assert!(!segments.is_empty(), "expected fMP4 media fragments");
        let mime = "video/mp4; codecs=\"avc1.42E01E, mp4a.40.2\"";

        let session = MseSession::new().expect("create mse session");
        session
            .add_source_buffer(1, mime)
            .expect("add source buffer");
        assert_eq!(session.ready_state(), "open");
        assert_eq!(session.error(), None);

        session
            .append_chunk(1, mime, &init)
            .expect("append init chunk");
        let temp_path = session.source_path().expect("source path after init");
        assert_eq!(
            std::fs::metadata(&temp_path).map(|m| m.len()).unwrap_or(0),
            init.len() as u64
        );
        let mut expected_len = init.len() as u64;
        for segment in &segments {
            session
                .append_chunk(1, mime, segment)
                .expect("append media fragment");
            expected_len += segment.len() as u64;
            assert_eq!(
                std::fs::metadata(&temp_path).map(|m| m.len()).unwrap_or(0),
                expected_len
            );
        }
        assert_eq!(session.source_path().as_deref(), Some(temp_path.as_str()));

        session.end_of_stream(None).expect("end of stream");
        assert_eq!(session.ready_state(), "ended");
        let state = session.state_json();
        assert!(state.contains("\"readyState\":\"ended\""), "state={state}");
        assert!(state.contains("\"decoding\":true"), "state={state}");
        assert!(state.contains("\"width\":160"), "state={state}");
        assert!(state.contains("\"height\":90"), "state={state}");
        assert!(state.contains("\"tempPath\""), "state={state}");
        assert!(session.duration_ms() > 1500.0, "duration={}", session.duration_ms());
        assert!(state.contains("\"durationMs\""), "state={state}");

        // The accumulated temp file must be decodable by the existing FFmpeg
        // Player pipeline.
        let player = Player::open(&temp_path, 160, 90).expect("open temp mse file");
        assert!(player.duration_ms > 1000.0, "player duration={}", player.duration_ms);
        player.play();
        let mut got_frame = false;
        for _ in 0..200 {
            thread::sleep(Duration::from_millis(50));
            let view = player.frame_view();
            if view.serial > 0 {
                let bytes = unsafe { std::slice::from_raw_parts(view.ptr, view.len) };
                assert_eq!(view.len, 160 * 90 * 4);
                assert!(bytes.iter().any(|&b| b != 0), "decoded MSE frame is blank");
                got_frame = true;
                break;
            }
        }
        assert!(got_frame, "MSE temp file did not produce decoded frames");
        player.pause();
        player.close();

        session.close().expect("close session");
        assert_eq!(session.ready_state(), "closed");
        assert!(!Path::new(&temp_path).exists(), "temp file should be removed");
        assert!(session.source_path().is_none());
        let closed_append = session.append_chunk(1, mime, &[0u8; 4]);
        assert!(closed_append.is_err());
        assert!(closed_append.unwrap_err().contains("closed"));
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn mse_session_ffi_reports_errors_ranges_and_type_support() {
        let _ffmpeg_guard = ffmpeg_test_guard();
        if !have_ffmpeg() {
            eprintln!("ffmpeg not available; skipping MSE FFI test");
            return;
        }
        let path = std::env::temp_dir().join("rb_mse_ffi_src.mp4");
        make_fragmented_clip(&path);
        let bytes = std::fs::read(&path).expect("read fragmented clip");
        let (init, segments) = split_fmp4(&bytes);
        assert!(!init.is_empty() && !segments.is_empty());

        let good_mime = CString::new("video/mp4; codecs=\"avc1.42E01E, mp4a.40.2\"").unwrap();
        let bad_mime = CString::new("video/bogus").unwrap();
        let null_mime = CString::new("video/mp4; codecs=\"vp9\"").unwrap();
        assert_eq!(mse_is_type_supported(good_mime.as_ptr()), 1);
        assert_eq!(mse_is_type_supported(bad_mime.as_ptr()), 0);
        assert_eq!(mse_is_type_supported(null_mime.as_ptr()), 0);
        assert_eq!(mse_is_type_supported(std::ptr::null()), 0);

        let session_id = mse_session_new();
        assert!(session_id > 0);
        assert_eq!(
            mse_session_add_source_buffer(session_id, 1, bad_mime.as_ptr()),
            -1
        );
        let err = take_mse_string(mse_session_last_error());
        assert!(err.contains("unsupported MIME"), "err={err}");

        assert_eq!(
            mse_session_append_chunk(session_id, 1, good_mime.as_ptr(), init.as_ptr(), init.len() as u64),
            0
        );
        // Append the first media fragment through the hex FFI variant.
        let hex = CString::new(hex_encode(&segments[0])).unwrap();
        assert_eq!(
            mse_session_append_hex(session_id, 1, good_mime.as_ptr(), hex.as_ptr()),
            0
        );
        for segment in segments.iter().skip(1) {
            assert_eq!(
                mse_session_append_chunk(
                    session_id,
                    1,
                    good_mime.as_ptr(),
                    segment.as_ptr(),
                    segment.len() as u64
                ),
                0
            );
        }
        let state_ptr = mse_session_state(session_id);
        assert!(!state_ptr.is_null());
        let state = take_mse_string(state_ptr);
        assert!(state.contains("\"readyState\":\"open\""), "state={state}");
        assert!(state.contains("\"decoding\":true"), "state={state}");
        assert!(
            state.contains(&format!("\"chunks\":{}", 1 + segments.len())),
            "state={state}"
        );

        let path_ptr = mse_source_path(session_id);
        let temp_path = take_mse_string(path_ptr);
        assert!(!temp_path.is_empty());
        assert!(Path::new(&temp_path).exists());
        assert_eq!(
            std::fs::metadata(&temp_path).map(|m| m.len()).unwrap_or(0),
            bytes.len() as u64
        );
        let sb_path = take_mse_string(mse_source_buffer_path(session_id, 1));
        assert_eq!(sb_path, temp_path);

        assert_eq!(mse_session_remove_range(session_id, 1, 0.5, 1.0), 0);
        assert_eq!(mse_session_remove_range(session_id, 1, -1.0, 1.0), -1);
        let range_err = take_mse_string(mse_session_last_error());
        assert!(range_err.contains("invalid remove range"), "err={range_err}");
        assert_eq!(mse_session_abort(session_id, 1), 0);
        assert_eq!(mse_session_change_type(session_id, 1, good_mime.as_ptr()), 0);

        let bad_eos = CString::new("bogus").unwrap();
        assert_eq!(mse_session_end_of_stream(session_id, bad_eos.as_ptr()), -1);
        assert_eq!(mse_session_end_of_stream(session_id, std::ptr::null()), 0);
        let ended_state = take_mse_string(mse_session_state(session_id));
        assert!(ended_state.contains("\"readyState\":\"ended\""), "state={ended_state}");
        assert!(ended_state.contains("\"width\":160"), "state={ended_state}");
        assert!(ended_state.contains("\"height\":90"), "state={ended_state}");
        assert!(ended_state.contains("\"buffered\":[[0,0.5]"), "state={ended_state}");
        assert_eq!(
            mse_session_append_chunk(session_id, 1, good_mime.as_ptr(), init.as_ptr(), init.len() as u64),
            -1
        );
        let ended_err = take_mse_string(mse_session_last_error());
        assert!(ended_err.contains("ended"), "err={ended_err}");

        assert_eq!(mse_session_close(session_id), 0);
        assert!(!Path::new(&temp_path).exists(), "close must remove temp file");
        let closed_state = take_mse_string(mse_session_state(session_id));
        assert!(
            closed_state.contains("\"readyState\":\"closed\""),
            "state={closed_state}"
        );
        assert!(closed_state.contains("\"tempPath\":\"\""), "state={closed_state}");
        assert_eq!(mse_session_close(session_id), 0);
        assert_eq!(
            mse_session_append_chunk(session_id, 1, good_mime.as_ptr(), init.as_ptr(), init.len() as u64),
            -1
        );
        let closed_err = take_mse_string(mse_session_last_error());
        assert!(closed_err.contains("closed"), "err={closed_err}");

        // Unknown session and endOfStream(error=decode).
        let missing = mse_session_state(0xdead_beef);
        assert!(missing.is_null());
        let missing_err = take_mse_string(mse_session_last_error());
        assert!(missing_err.contains("not found"), "err={missing_err}");

        let err_session = mse_session_new();
        assert!(err_session > 0);
        assert_eq!(
            mse_session_append_chunk(err_session, 1, good_mime.as_ptr(), init.as_ptr(), init.len() as u64),
            0
        );
        let decode_err = CString::new("decode").unwrap();
        assert_eq!(mse_session_end_of_stream(err_session, decode_err.as_ptr()), 0);
        let err_state = take_mse_string(mse_session_state(err_session));
        assert!(
            err_state.contains("\"error\":\"decode\""),
            "state={err_state}"
        );
        assert_eq!(mse_session_close(err_session), 0);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn media_codec_capabilities_json_reports_matrix_and_drm_status() {
        let json = codec_capabilities_json();
        assert!(json.contains("\"backend\":\"ffmpeg\""), "json={json}");
        for key in [
            "h264", "hevc", "vp8", "vp9", "av1", "aac", "opus", "mp3", "ac3", "eac3",
            "flac", "mp4", "webm", "mkv", "hls", "dash",
        ] {
            assert!(
                json.contains(&format!("\"{key}\":")),
                "capability matrix missing {key}: {json}"
            );
        }
        assert!(json.contains("\"widevine\""), "json={json}");
        assert!(json.contains("\"fairplay\""), "json={json}");
        assert!(json.contains("\"playready\""), "json={json}");
        assert!(json.contains("\"externalKeys\":true"), "json={json}");
        assert!(
            json.contains("\"platformCdm\":{\"available\":false"),
            "platform CDM must be reported honestly as unavailable: {json}"
        );
        assert!(json.contains("\"supportsEncryptedMse\":true"), "json={json}");
        if have_ffmpeg() {
            assert!(json.contains("\"ffmpegAvailable\":true"), "json={json}");
            assert!(json.contains("\"h264\":true"), "json={json}");
            assert!(json.contains("\"aac\":true"), "json={json}");
            assert!(json.contains("\"mp4\":true"), "json={json}");
        }
        let ptr = media_codec_capabilities_json();
        assert!(!ptr.is_null());
        let via_ffi = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        media_codec_capabilities_free_string(ptr);
        assert_eq!(via_ffi, json);
    }

    #[test]
    fn media_drm_key_validates_hex_16_bytes() {
        let key = MediaDrmKey::parse(
            "AABBCCDDEEFF00112233445566778899",
            "0x00112233445566778899aabbccddeeff",
        )
        .expect("valid key");
        assert_eq!(key.kid, "aabbccddeeff00112233445566778899");
        assert_eq!(key.key, "00112233445566778899aabbccddeeff");
        assert!(MediaDrmKey::parse("abcd", "00112233445566778899aabbccddeeff").is_err());
        assert!(MediaDrmKey::parse(
            "aabbccddeeff00112233445566778899",
            "zz112233445566778899aabbccddeeff"
        )
        .is_err());
        assert!(MediaDrmKey::parse(
            "aabbccddeeff00112233445566778899",
            "00112233445566778899aabbccddeeff00"
        )
        .is_err());
    }

    fn make_encrypted_fragmented_clip(path: &PathBuf, key: &str, kid: &str) {
        let status = Command::new("ffmpeg")
            .args([
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=160x90:rate=15:duration=2",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-pix_fmt",
                "yuv420p",
                "-g",
                "15",
                "-keyint_min",
                "15",
                "-sc_threshold",
                "0",
                "-encryption_scheme",
                "cenc-aes-ctr",
                "-encryption_key",
                key,
                "-encryption_kid",
                kid,
                "-movflags",
                "frag_keyframe+empty_moov+default_base_moof",
                "-f",
                "mp4",
                path.to_str().unwrap(),
            ])
            .stdin(Stdio::null())
            .status()
            .expect("spawn ffmpeg encrypted fragmented clip");
        assert!(status.success(), "failed to generate encrypted fMP4 clip");
    }

    #[test]
    fn mse_encrypted_fmp4_add_key_decrypts_and_wrong_key_errors_clearly() {
        let _ffmpeg_guard = ffmpeg_test_guard();
        if !have_ffmpeg() {
            eprintln!("ffmpeg not available; skipping encrypted MSE test");
            return;
        }
        let path = std::env::temp_dir().join("rb_mse_encrypted_src.mp4");
        let key = "00112233445566778899aabbccddeeff";
        let kid = "aabbccddeeff00112233445566778899";
        let wrong_key = "ffeeddccbbaa99887766554433221100";
        make_encrypted_fragmented_clip(&path, key, kid);
        let bytes = std::fs::read(&path).expect("read encrypted fragmented clip");
        let (init, segments) = split_fmp4(&bytes);
        assert!(!init.is_empty() && !segments.is_empty());

        let session_id = mse_session_new();
        assert!(session_id > 0);
        let mime_text = "video/mp4; codecs=\"avc1.42E01E\"; encrypted";
        let mime = CString::new(mime_text).unwrap();
        assert_eq!(mse_session_add_source_buffer(session_id, 1, mime.as_ptr()), 0);
        assert_eq!(
            mse_session_append_chunk(
                session_id,
                1,
                mime.as_ptr(),
                init.as_ptr(),
                init.len() as u64
            ),
            0
        );
        for segment in &segments {
            assert_eq!(
                mse_session_append_chunk(
                    session_id,
                    1,
                    mime.as_ptr(),
                    segment.as_ptr(),
                    segment.len() as u64
                ),
                0
            );
        }

        // Encrypted chunks without a key report a clear required-key error and
        // do not expose the raw ciphertext as the decodable temp path.
        let no_key_state = take_mse_string(mse_session_state(session_id));
        assert!(no_key_state.contains("\"encrypted\":true"), "{no_key_state}");
        assert!(no_key_state.contains("\"keyCount\":0"), "{no_key_state}");
        assert!(
            no_key_state.contains("\"error\":\"encrypted media requires a content key"),
            "state={no_key_state}"
        );
        let no_key_path = take_mse_string(mse_source_path(session_id));
        assert!(no_key_path.is_empty(), "raw ciphertext leaked as temp path");

        let kid_c = CString::new(kid).unwrap();
        let wrong_c = CString::new(wrong_key).unwrap();
        assert_eq!(
            media_mse_add_key(session_id, kid_c.as_ptr(), wrong_c.as_ptr()),
            -1
        );
        let wrong_err = take_mse_string(mse_session_last_error());
        assert!(
            wrong_err.to_lowercase().contains("decrypt")
                && wrong_err.to_lowercase().contains("key"),
            "wrong-key error must be clear: {wrong_err}"
        );
        let wrong_state = take_mse_string(mse_session_state(session_id));
        assert!(
            wrong_state.contains("\"error\":\"CENC decryption failed"),
            "state={wrong_state}"
        );

        let key_c = CString::new(key).unwrap();
        assert_eq!(
            media_mse_add_key(session_id, kid_c.as_ptr(), key_c.as_ptr()),
            0,
            "correct key should decrypt: {}",
            take_mse_string(mse_session_last_error())
        );
        let state = take_mse_string(mse_session_state(session_id));
        assert!(state.contains("\"encrypted\":true"), "state={state}");
        assert!(state.contains("\"keyCount\":1"), "state={state}");
        assert!(state.contains("\"decrypted\":true"), "state={state}");
        assert!(state.contains("\"decoding\":true"), "state={state}");
        assert!(state.contains("\"width\":160"), "state={state}");
        assert!(state.contains("\"height\":90"), "state={state}");
        assert!(!state.contains("\"error\":\"CENC"), "state={state}");
        let dec_path = take_mse_string(mse_source_path(session_id));
        assert!(!dec_path.is_empty());
        assert!(Path::new(&dec_path).exists());
        let raw_path = take_mse_string(mse_session_source_path(session_id));
        assert_eq!(raw_path, dec_path, "mse_session_source_path aliases source_path");

        let player = Player::open(&dec_path, 160, 90).expect("open decrypted MSE file");
        assert!(player.duration_ms > 1000.0, "duration={}", player.duration_ms);
        player.play();
        let mut got_frame = false;
        for _ in 0..200 {
            thread::sleep(Duration::from_millis(50));
            let view = player.frame_view();
            if view.serial > 0 {
                let frame = unsafe { std::slice::from_raw_parts(view.ptr, view.len) };
                assert_eq!(view.len, 160 * 90 * 4);
                assert!(frame.iter().any(|&b| b != 0), "decrypted frame is blank");
                got_frame = true;
                break;
            }
        }
        assert!(got_frame, "decrypted MSE file did not produce frames");
        player.pause();
        player.close();

        assert_eq!(mse_session_close(session_id), 0);
        assert!(!Path::new(&dec_path).exists(), "decrypted temp file removed");
        let _ = std::fs::remove_file(&path);
    }
}

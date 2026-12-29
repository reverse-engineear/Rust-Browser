use std::collections::VecDeque;
use std::fmt;
use std::io::Read;
use std::path::PathBuf;
use std::process::Child;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::ffmpeg;
use crate::frame::{Frame, FrameBuffer, FrameError, MAX_FRAME_DIMENSION};
use crate::protocol::Event;

pub const DEFAULT_FPS: f64 = 24.0;
pub const MIN_FPS: f64 = 1.0;
pub const MAX_FPS: f64 = 60.0;
pub const MIN_RATE: f64 = 0.25;
pub const MAX_RATE: f64 = 4.0;
pub const MAX_VOLUME: f64 = 2.0;

#[derive(Clone, Debug)]
pub struct PlayerConfig {
    pub ffmpeg_bin: PathBuf,
    pub ffprobe_bin: Option<PathBuf>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub fps: f64,
    pub ring_capacity: usize,
    pub event_capacity: usize,
    pub max_frame_bytes: usize,
    pub volume: f64,
    pub max_width: Option<u32>,
    pub max_height: Option<u32>,
}

impl Default for PlayerConfig {
    fn default() -> Self {
        PlayerConfig {
            ffmpeg_bin: PathBuf::from("ffmpeg"),
            ffprobe_bin: None,
            width: None,
            height: None,
            fps: DEFAULT_FPS,
            ring_capacity: 8,
            event_capacity: 256,
            max_frame_bytes: crate::frame::DEFAULT_MAX_FRAME_BYTES,
            volume: 1.0,
            max_width: None,
            max_height: None,
        }
    }
}

impl PlayerConfig {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_ffmpeg_bin(mut self, binary: impl Into<PathBuf>) -> Self {
        self.ffmpeg_bin = binary.into();
        self
    }

    pub fn with_ffprobe_bin(mut self, binary: Option<PathBuf>) -> Self {
        self.ffprobe_bin = binary;
        self
    }

    pub fn with_size(mut self, width: u32, height: u32) -> Self {
        self.width = Some(width);
        self.height = Some(height);
        self
    }

    pub fn with_fps(mut self, fps: f64) -> Self {
        self.fps = fps;
        self
    }

    pub fn with_ring_capacity(mut self, capacity: usize) -> Self {
        self.ring_capacity = capacity;
        self
    }

    pub fn with_max_dimensions(mut self, width: u32, height: u32) -> Self {
        self.max_width = Some(width);
        self.max_height = Some(height);
        self
    }

    fn normalized(&self) -> EngineConfig {
        let fps = if self.fps.is_finite() {
            self.fps.clamp(MIN_FPS, MAX_FPS)
        } else {
            DEFAULT_FPS
        };
        let volume = if self.volume.is_finite() {
            self.volume.clamp(0.0, MAX_VOLUME)
        } else {
            1.0
        };
        let ffmpeg_bin = if self.ffmpeg_bin.as_os_str().is_empty() {
            PathBuf::from("ffmpeg")
        } else {
            self.ffmpeg_bin.clone()
        };
        EngineConfig {
            ffmpeg_bin,
            ffprobe_bin: self.ffprobe_bin.clone(),
            width: self.width.filter(|width| *width > 0),
            height: self.height.filter(|height| *height > 0),
            fps,
            max_frame_bytes: self.max_frame_bytes.max(4),
            volume,
            max_width: self.max_width.filter(|width| *width > 0),
            max_height: self.max_height.filter(|height| *height > 0),
        }
    }
}

struct EngineConfig {
    ffmpeg_bin: PathBuf,
    ffprobe_bin: Option<PathBuf>,
    width: Option<u32>,
    height: Option<u32>,
    fps: f64,
    max_frame_bytes: usize,
    volume: f64,
    max_width: Option<u32>,
    max_height: Option<u32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Empty,
    Loading,
    Ready,
    Playing,
    Paused,
    Ended,
    Stopped,
    Closed,
    Error,
}

impl State {
    pub fn as_str(self) -> &'static str {
        match self {
            State::Empty => "empty",
            State::Loading => "loading",
            State::Ready => "ready",
            State::Playing => "playing",
            State::Paused => "paused",
            State::Ended => "ended",
            State::Stopped => "stopped",
            State::Closed => "closed",
            State::Error => "error",
        }
    }
}

impl fmt::Display for State {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct MediaInfo {
    pub source: String,
    pub width: u32,
    pub height: u32,
    pub duration_ms: f64,
    pub fps: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub enum PlayerError {
    InvalidState { action: &'static str, state: State },
    Closed,
    LoadFailed(String),
    NoSource,
    InvalidArgument(String),
    DecoderFailed(String),
}

impl PlayerError {
    pub fn code(&self) -> &'static str {
        match self {
            PlayerError::InvalidState { .. } => "invalid_state",
            PlayerError::Closed => "closed",
            PlayerError::LoadFailed(_) => "load_failed",
            PlayerError::NoSource => "no_source",
            PlayerError::InvalidArgument(_) => "invalid_argument",
            PlayerError::DecoderFailed(_) => "decoder_failed",
        }
    }
}

impl fmt::Display for PlayerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PlayerError::InvalidState { action, state } => {
                write!(f, "cannot {action} while player is {state}")
            }
            PlayerError::Closed => f.write_str("player is closed"),
            PlayerError::LoadFailed(message) => write!(f, "failed to load media: {message}"),
            PlayerError::NoSource => f.write_str("no media source is loaded"),
            PlayerError::InvalidArgument(message) => write!(f, "invalid argument: {message}"),
            PlayerError::DecoderFailed(message) => write!(f, "decoder failed: {message}"),
        }
    }
}

impl std::error::Error for PlayerError {}

struct EventQueueState {
    events: VecDeque<Event>,
    closed: bool,
    dropped: u64,
}

struct EventQueue {
    state: Mutex<EventQueueState>,
    cv: Condvar,
    capacity: usize,
}

impl EventQueue {
    fn new(capacity: usize) -> Self {
        let capacity = capacity.max(1);
        EventQueue {
            state: Mutex::new(EventQueueState {
                events: VecDeque::with_capacity(capacity),
                closed: false,
                dropped: 0,
            }),
            cv: Condvar::new(),
            capacity,
        }
    }

    fn lock(&self) -> MutexGuard<'_, EventQueueState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn push(&self, event: Event) -> bool {
        let mut state = self.lock();
        if state.closed {
            return false;
        }
        if state.events.len() >= self.capacity {
            state.events.pop_front();
            state.dropped = state.dropped.saturating_add(1);
        }
        state.events.push_back(event);
        drop(state);
        self.cv.notify_all();
        true
    }

    fn pop(&self) -> Option<Event> {
        self.lock().events.pop_front()
    }

    fn wait_pop(&self, timeout: Duration) -> Option<Event> {
        let started = Instant::now();
        let mut state = self.lock();
        loop {
            if let Some(event) = state.events.pop_front() {
                return Some(event);
            }
            if state.closed {
                return None;
            }
            let elapsed = started.elapsed();
            if elapsed >= timeout {
                return None;
            }
            let (guard, _) = self
                .cv
                .wait_timeout(state, timeout - elapsed)
                .unwrap_or_else(|e| e.into_inner());
            state = guard;
        }
    }

    fn drain(&self) -> Vec<Event> {
        self.lock().events.drain(..).collect()
    }

    fn len(&self) -> usize {
        self.lock().events.len()
    }

    fn dropped(&self) -> u64 {
        self.lock().dropped
    }

    fn close(&self) {
        let mut state = self.lock();
        state.closed = true;
        drop(state);
        self.cv.notify_all();
    }
}

struct Control {
    state: State,
    source: Option<String>,
    info: Option<MediaInfo>,
    generation: u64,
    playing: bool,
    needs_frame: bool,
    closed: bool,
    start_ms: f64,
    position_ms: f64,
    rate: f64,
    volume: f64,
    last_error: Option<String>,
    next_serial: u64,
    extra_args: Vec<String>,
}

struct Shared {
    ctl: Mutex<Control>,
    cv: Condvar,
    child: Mutex<Option<(u64, Child)>>,
    frames: FrameBuffer,
    events: EventQueue,
    config: EngineConfig,
}

impl Shared {
    fn lock_ctl(&self) -> MutexGuard<'_, Control> {
        self.ctl.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn lock_child(&self) -> MutexGuard<'_, Option<(u64, Child)>> {
        self.child.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn emit(&self, event: Event) {
        let _ = self.events.push(event);
    }

    fn kill_child_except(&self, keep_generation: u64) {
        let stale = {
            let mut slot = self.lock_child();
            match slot.as_ref() {
                Some((generation, _)) if *generation != keep_generation => {
                    slot.take().map(|(_, child)| child)
                }
                _ => None,
            }
        };
        if let Some(mut child) = stale {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    fn take_child(&self, generation: u64) -> Option<Child> {
        let mut slot = self.lock_child();
        match slot.as_ref() {
            Some((child_generation, _)) if *child_generation == generation => {
                slot.take().map(|(_, child)| child)
            }
            _ => None,
        }
    }
}

pub struct MediaEngine {
    shared: Arc<Shared>,
    worker: Mutex<Option<JoinHandle<()>>>,
    load_lock: Mutex<()>,
}

pub type Player = MediaEngine;

impl Default for MediaEngine {
    fn default() -> Self {
        MediaEngine::new(PlayerConfig::default())
    }
}

impl MediaEngine {
    pub fn new(config: PlayerConfig) -> Self {
        let normalized = config.normalized();
        let frames = FrameBuffer::new(config.ring_capacity.max(1), normalized.max_frame_bytes);
        let events = EventQueue::new(config.event_capacity);
        let shared = Arc::new(Shared {
            ctl: Mutex::new(Control {
                state: State::Empty,
                source: None,
                info: None,
                generation: 0,
                playing: false,
                needs_frame: false,
                closed: false,
                start_ms: 0.0,
                position_ms: 0.0,
                rate: 1.0,
                volume: normalized.volume,
                last_error: None,
                next_serial: 0,
                extra_args: Vec::new(),
            }),
            cv: Condvar::new(),
            child: Mutex::new(None),
            frames,
            events,
            config: normalized,
        });
        let worker_shared = Arc::clone(&shared);
        let handle = thread::Builder::new()
            .name("waterfox-custom-player".into())
            .spawn(move || worker_main(worker_shared))
            .expect("failed to spawn media worker thread");
        MediaEngine {
            shared,
            worker: Mutex::new(Some(handle)),
            load_lock: Mutex::new(()),
        }
    }

    pub fn with_defaults() -> Self {
        MediaEngine::new(PlayerConfig::default())
    }

    fn fail(&self, error: PlayerError) -> PlayerError {
        if !matches!(error, PlayerError::Closed) {
            let message = error.to_string();
            {
                let mut ctl = self.shared.lock_ctl();
                if !ctl.closed {
                    ctl.last_error = Some(message.clone());
                }
            }
            self.shared.emit(Event::Error {
                code: error.code().to_string(),
                message,
            });
        }
        error
    }

    fn fail_load(&self, message: String) -> PlayerError {
        let mut ctl = self.shared.lock_ctl();
        if ctl.closed {
            return PlayerError::Closed;
        }
        ctl.state = State::Error;
        ctl.playing = false;
        ctl.needs_frame = false;
        ctl.source = None;
        ctl.info = None;
        ctl.last_error = Some(message.clone());
        ctl.generation = ctl.generation.wrapping_add(1);
        drop(ctl);
        self.shared.emit(Event::Error {
            code: "load_failed".into(),
            message: message.clone(),
        });
        self.shared.emit(Event::StateChanged {
            state: State::Error.as_str().into(),
        });
        PlayerError::LoadFailed(message)
    }

    pub fn open(&self, source: impl Into<String>) -> Result<MediaInfo, PlayerError> {
        self.load(source)
    }

    pub fn load(&self, source: impl Into<String>) -> Result<MediaInfo, PlayerError> {
        self.load_internal(source.into(), Vec::new())
    }

    pub(crate) fn load_with_extra_args(
        &self,
        source: impl Into<String>,
        extra_args: &str,
    ) -> Result<MediaInfo, PlayerError> {
        let args = extra_args.split_whitespace().map(str::to_owned).collect();
        self.load_internal(source.into(), args)
    }

    fn load_internal(
        &self,
        source: String,
        extra_args: Vec<String>,
    ) -> Result<MediaInfo, PlayerError> {
        let _load_guard = self.load_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.shared.lock_ctl().closed {
            return Err(PlayerError::Closed);
        }
        if source.trim().is_empty() {
            return Err(self.fail(PlayerError::InvalidArgument(
                "source must not be empty".into(),
            )));
        }
        let loading_generation = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.state = State::Loading;
            ctl.playing = false;
            ctl.needs_frame = false;
            ctl.source = None;
            ctl.info = None;
            ctl.start_ms = 0.0;
            ctl.position_ms = 0.0;
            ctl.last_error = None;
            ctl.extra_args = extra_args;
            ctl.generation
        };
        self.shared.kill_child_except(loading_generation);
        self.shared.cv.notify_all();
        self.shared.frames.clear();
        self.shared.emit(Event::StateChanged {
            state: State::Loading.as_str().into(),
        });

        let ffprobe_bin = ffmpeg::resolve_ffprobe_bin(
            &self.shared.config.ffmpeg_bin,
            self.shared.config.ffprobe_bin.as_deref(),
        );
        let probe = match ffmpeg::probe_media(
            &self.shared.config.ffmpeg_bin,
            &ffprobe_bin,
            &source,
        ) {
            Ok(probe) => probe,
            Err(message) => {
                let error = self.fail_load(message);
                return Err(error);
            }
        };
        let (width, height) = match (self.shared.config.width, self.shared.config.height) {
            (Some(width), Some(height)) => (width, height),
            (None, None) => match (probe.width, probe.height) {
                (Some(width), Some(height)) => (width, height),
                _ => {
                    let message = match probe.detail {
                        Some(detail) => {
                            format!("could not determine video dimensions for {source}: {detail}")
                        }
                        None => format!(
                            "could not determine video dimensions for {source}: no video stream found"
                        ),
                    };
                    let error = self.fail_load(message);
                    return Err(error);
                }
            },
            _ => {
                let error =
                    self.fail_load("both width and height must be configured together".into());
                return Err(error);
            }
        };
        if width > MAX_FRAME_DIMENSION || height > MAX_FRAME_DIMENSION {
            let error = self.fail_load(format!(
                "frame dimensions {width}x{height} exceed maximum {MAX_FRAME_DIMENSION}"
            ));
            return Err(error);
        }
        if let Some(max_width) = self.shared.config.max_width {
            if width > max_width {
                let error = self.fail_load(format!(
                    "frame width {width} exceeds configured maximum {max_width}"
                ));
                return Err(error);
            }
        }
        if let Some(max_height) = self.shared.config.max_height {
            if height > max_height {
                let error = self.fail_load(format!(
                    "frame height {height} exceeds configured maximum {max_height}"
                ));
                return Err(error);
            }
        }
        let Some(frame_bytes) = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(4))
        else {
            let error = self.fail_load(format!("frame dimensions {width}x{height} overflow"));
            return Err(error);
        };
        if frame_bytes > self.shared.config.max_frame_bytes {
            let limit = self.shared.config.max_frame_bytes;
            let error = self.fail_load(format!(
                "frame size {frame_bytes} bytes for {width}x{height} exceeds limit of {limit} bytes"
            ));
            return Err(error);
        }
        let duration_ms = probe
            .duration_ms
            .filter(|duration| duration.is_finite() && *duration >= 0.0)
            .unwrap_or(0.0);
        let info = MediaInfo {
            source: source.clone(),
            width,
            height,
            duration_ms,
            fps: self.shared.config.fps,
        };
        {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.state = State::Ready;
            ctl.playing = false;
            ctl.needs_frame = false;
            ctl.source = Some(source.clone());
            ctl.info = Some(info.clone());
            ctl.start_ms = 0.0;
            ctl.position_ms = 0.0;
            ctl.last_error = None;
        }
        self.shared.cv.notify_all();
        self.shared.emit(Event::Loaded {
            source,
            width,
            height,
            duration_ms,
            fps: info.fps,
        });
        self.shared.emit(Event::StateChanged {
            state: State::Ready.as_str().into(),
        });
        Ok(info)
    }

    pub fn play(&self) -> Result<(), PlayerError> {
        let generation = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            match ctl.state {
                State::Playing => return Ok(()),
                State::Ready | State::Paused | State::Stopped | State::Ended => {}
                state => {
                    drop(ctl);
                    return Err(self.fail(PlayerError::InvalidState {
                        action: "play",
                        state,
                    }));
                }
            }
            if ctl.source.is_none() || ctl.info.is_none() {
                drop(ctl);
                return Err(self.fail(PlayerError::NoSource));
            }
            if ctl.state == State::Ended {
                ctl.start_ms = 0.0;
                ctl.position_ms = 0.0;
            }
            ctl.state = State::Playing;
            ctl.playing = true;
            ctl.needs_frame = false;
            ctl.last_error = None;
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.generation
        };
        self.shared.kill_child_except(generation);
        self.shared.cv.notify_all();
        self.shared.emit(Event::StateChanged {
            state: State::Playing.as_str().into(),
        });
        Ok(())
    }

    pub fn pause(&self) -> Result<(), PlayerError> {
        let generation = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            match ctl.state {
                State::Paused | State::Ready | State::Stopped | State::Ended => return Ok(()),
                State::Playing => {}
                state => {
                    drop(ctl);
                    return Err(self.fail(PlayerError::InvalidState {
                        action: "pause",
                        state,
                    }));
                }
            }
            ctl.start_ms = ctl.position_ms;
            ctl.state = State::Paused;
            ctl.playing = false;
            ctl.needs_frame = false;
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.generation
        };
        self.shared.kill_child_except(generation);
        self.shared.cv.notify_all();
        self.shared.emit(Event::StateChanged {
            state: State::Paused.as_str().into(),
        });
        Ok(())
    }

    pub fn seek(&self, position_ms: f64) -> Result<(), PlayerError> {
        if !position_ms.is_finite() {
            if self.shared.lock_ctl().closed {
                return Err(PlayerError::Closed);
            }
            return Err(self.fail(PlayerError::InvalidArgument(
                "position_ms must be finite".into(),
            )));
        }
        let mut state_event = None;
        let generation = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            if !matches!(
                ctl.state,
                State::Ready | State::Playing | State::Paused | State::Ended | State::Stopped
            ) {
                let state = ctl.state;
                drop(ctl);
                return Err(self.fail(PlayerError::InvalidState {
                    action: "seek",
                    state,
                }));
            }
            let duration = ctl
                .info
                .as_ref()
                .map(|info| info.duration_ms)
                .unwrap_or(0.0);
            let mut target = position_ms.max(0.0);
            if duration > 0.0 && target > duration {
                target = duration;
            }
            ctl.start_ms = target;
            ctl.position_ms = target;
            if ctl.state == State::Playing {
                ctl.needs_frame = false;
            } else {
                ctl.playing = false;
                ctl.needs_frame = true;
                if matches!(ctl.state, State::Ended | State::Stopped) {
                    ctl.state = State::Paused;
                    state_event = Some(State::Paused);
                }
            }
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.generation
        };
        self.shared.kill_child_except(generation);
        self.shared.cv.notify_all();
        if let Some(state) = state_event {
            self.shared.emit(Event::StateChanged {
                state: state.as_str().into(),
            });
        }
        Ok(())
    }

    pub fn set_rate(&self, rate: f64) -> Result<(), PlayerError> {
        if !rate.is_finite() {
            if self.shared.lock_ctl().closed {
                return Err(PlayerError::Closed);
            }
            return Err(self.fail(PlayerError::InvalidArgument(
                "rate must be finite".into(),
            )));
        }
        let clamped = rate.clamp(MIN_RATE, MAX_RATE);
        let interrupt = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            if (ctl.rate - clamped).abs() <= 1e-9 {
                return Ok(());
            }
            ctl.rate = clamped;
            if ctl.state == State::Playing {
                ctl.start_ms = ctl.position_ms;
                ctl.needs_frame = false;
                ctl.generation = ctl.generation.wrapping_add(1);
                Some(ctl.generation)
            } else {
                None
            }
        };
        if let Some(generation) = interrupt {
            self.shared.kill_child_except(generation);
            self.shared.cv.notify_all();
        }
        Ok(())
    }

    pub fn set_volume(&self, volume: f64) -> Result<(), PlayerError> {
        if !volume.is_finite() {
            if self.shared.lock_ctl().closed {
                return Err(PlayerError::Closed);
            }
            return Err(self.fail(PlayerError::InvalidArgument(
                "volume must be finite".into(),
            )));
        }
        let clamped = volume.clamp(0.0, MAX_VOLUME);
        let mut ctl = self.shared.lock_ctl();
        if ctl.closed {
            return Err(PlayerError::Closed);
        }
        ctl.volume = clamped;
        Ok(())
    }

    pub fn stop(&self) -> Result<(), PlayerError> {
        let generation = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return Err(PlayerError::Closed);
            }
            match ctl.state {
                State::Stopped => return Ok(()),
                State::Ready
                | State::Playing
                | State::Paused
                | State::Ended
                | State::Error => {}
                state => {
                    drop(ctl);
                    return Err(self.fail(PlayerError::InvalidState {
                        action: "stop",
                        state,
                    }));
                }
            }
            ctl.state = State::Stopped;
            ctl.playing = false;
            ctl.needs_frame = false;
            ctl.start_ms = 0.0;
            ctl.position_ms = 0.0;
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.generation
        };
        self.shared.kill_child_except(generation);
        self.shared.cv.notify_all();
        self.shared.emit(Event::StateChanged {
            state: State::Stopped.as_str().into(),
        });
        Ok(())
    }

    pub fn close(&self) {
        let generation = {
            let mut ctl = self.shared.lock_ctl();
            if ctl.closed {
                return;
            }
            ctl.closed = true;
            ctl.playing = false;
            ctl.needs_frame = false;
            ctl.state = State::Closed;
            ctl.generation = ctl.generation.wrapping_add(1);
            ctl.generation
        };
        self.shared.kill_child_except(generation);
        self.shared.cv.notify_all();
        let handle = self.worker.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(handle) = handle {
            let _ = handle.join();
        }
        self.shared.emit(Event::StateChanged {
            state: State::Closed.as_str().into(),
        });
        self.shared.events.close();
        self.shared.frames.close();
    }

    pub fn state(&self) -> State {
        self.shared.lock_ctl().state
    }

    pub fn info(&self) -> Option<MediaInfo> {
        self.shared.lock_ctl().info.clone()
    }

    pub fn source(&self) -> Option<String> {
        self.shared.lock_ctl().source.clone()
    }

    pub fn duration_ms(&self) -> f64 {
        self.shared
            .lock_ctl()
            .info
            .as_ref()
            .map(|info| info.duration_ms)
            .unwrap_or(0.0)
    }

    pub fn dimensions(&self) -> Option<(u32, u32)> {
        self.shared
            .lock_ctl()
            .info
            .as_ref()
            .map(|info| (info.width, info.height))
    }

    pub fn position_ms(&self) -> f64 {
        self.shared.lock_ctl().position_ms
    }

    pub fn rate(&self) -> f64 {
        self.shared.lock_ctl().rate
    }

    pub fn volume(&self) -> f64 {
        self.shared.lock_ctl().volume
    }

    pub fn last_error(&self) -> Option<String> {
        self.shared.lock_ctl().last_error.clone()
    }

    pub fn is_playing(&self) -> bool {
        self.shared.lock_ctl().state == State::Playing
    }

    pub fn frame_buffer(&self) -> FrameBuffer {
        self.shared.frames.clone()
    }

    pub(crate) fn generation(&self) -> u64 {
        self.shared.lock_ctl().generation
    }

    pub fn latest_frame(&self) -> Option<Frame> {
        self.shared.frames.latest()
    }

    pub fn wait_for_frame(&self, after_serial: u64, timeout: Duration) -> Option<Frame> {
        self.shared.frames.wait_for_frame(after_serial, timeout)
    }

    pub fn pop_event(&self) -> Option<Event> {
        self.shared.events.pop()
    }

    pub fn wait_event(&self, timeout: Duration) -> Option<Event> {
        self.shared.events.wait_pop(timeout)
    }

    pub fn drain_events(&self) -> Vec<Event> {
        self.shared.events.drain()
    }

    pub fn pending_event_count(&self) -> usize {
        self.shared.events.len()
    }

    pub fn dropped_event_count(&self) -> u64 {
        self.shared.events.dropped()
    }

    pub fn emit_error_event(&self, code: &str, message: impl Into<String>) {
        self.shared.emit(Event::Error {
            code: code.to_string(),
            message: message.into(),
        });
    }
}

impl Drop for MediaEngine {
    fn drop(&mut self) {
        self.close();
    }
}

struct Job {
    generation: u64,
    playing: bool,
    source: String,
    start_ms: f64,
    rate: f64,
    width: u32,
    height: u32,
    fps: f64,
    extra_args: Vec<String>,
}

enum ReadOutcome {
    Frame,
    Eof,
    Truncated,
}

enum JobOutcome {
    Stopped,
    Eof,
    Failed(String),
}

fn read_frame<R: Read>(reader: &mut R, buffer: &mut [u8]) -> std::io::Result<ReadOutcome> {
    let mut filled = 0;
    while filled < buffer.len() {
        match reader.read(&mut buffer[filled..]) {
            Ok(0) => {
                return Ok(if filled == 0 {
                    ReadOutcome::Eof
                } else {
                    ReadOutcome::Truncated
                });
            }
            Ok(read) => filled += read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    Ok(ReadOutcome::Frame)
}

fn worker_fail(shared: &Shared, generation: u64, message: String) {
    let mut ctl = shared.lock_ctl();
    if ctl.closed || ctl.generation != generation {
        return;
    }
    ctl.state = State::Error;
    ctl.playing = false;
    ctl.needs_frame = false;
    ctl.last_error = Some(message.clone());
    drop(ctl);
    shared.emit(Event::Error {
        code: "decoder_failed".into(),
        message,
    });
    shared.emit(Event::StateChanged {
        state: State::Error.as_str().into(),
    });
    shared.cv.notify_all();
}

fn worker_main(shared: Arc<Shared>) {
    loop {
        let job = {
            let mut ctl = shared.lock_ctl();
            loop {
                if ctl.closed {
                    return;
                }
                if ctl.playing || ctl.needs_frame {
                    if let (Some(source), Some(info)) = (ctl.source.clone(), ctl.info.clone()) {
                        break Job {
                            generation: ctl.generation,
                            playing: ctl.playing,
                            source,
                            start_ms: ctl.start_ms,
                            rate: ctl.rate,
                            width: info.width,
                            height: info.height,
                            fps: info.fps,
                            extra_args: ctl.extra_args.clone(),
                        };
                    }
                }
                ctl = shared
                    .cv
                    .wait(ctl)
                    .unwrap_or_else(|e| e.into_inner());
            }
        };
        run_job(&shared, job);
    }
}

fn run_job(shared: &Shared, job: Job) {
    let Some(stride) = (job.width as usize).checked_mul(4) else {
        worker_fail(
            shared,
            job.generation,
            format!("invalid frame width {}", job.width),
        );
        return;
    };
    let Some(frame_bytes) = stride.checked_mul(job.height as usize) else {
        worker_fail(
            shared,
            job.generation,
            format!("invalid frame size {}x{}", job.width, job.height),
        );
        return;
    };
    let mut command = ffmpeg::decode_command(
        &shared.config.ffmpeg_bin,
        &job.source,
        job.start_ms,
        job.fps,
        job.width,
        job.height,
        &job.extra_args,
    );
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => {
            worker_fail(
                shared,
                job.generation,
                format!(
                    "failed to start {}: {error}",
                    shared.config.ffmpeg_bin.display()
                ),
            );
            return;
        }
    };
    let mut stdout = match child.stdout.take() {
        Some(stdout) => stdout,
        None => {
            let _ = child.kill();
            let _ = child.wait();
            worker_fail(
                shared,
                job.generation,
                "ffmpeg decoder did not expose stdout".into(),
            );
            return;
        }
    };
    let stderr_thread = child.stderr.take().map(ffmpeg::spawn_stderr_reader);

    let mut pending_child = Some(child);
    let mut previous_child: Option<Child> = None;
    let mut installed = false;
    {
        let mut slot = shared.lock_child();
        let ctl = shared.lock_ctl();
        if !ctl.closed && ctl.generation == job.generation {
            if let Some(pending) = pending_child.take() {
                previous_child = slot.replace((job.generation, pending)).map(|(_, child)| child);
                installed = true;
            }
        }
    }
    if let Some(mut old_child) = previous_child {
        let _ = old_child.kill();
        let _ = old_child.wait();
    }
    if !installed {
        if let Some(mut pending) = pending_child.take() {
            let _ = pending.kill();
            let _ = pending.wait();
        }
        if let Some(handle) = stderr_thread {
            let _ = handle.join();
        }
        return;
    }

    let mut frame_index: u64 = 0;
    let mut outcome = JobOutcome::Stopped;
    let wall_start = Instant::now();
    loop {
        {
            let ctl = shared.lock_ctl();
            if ctl.closed || ctl.generation != job.generation {
                break;
            }
            if job.playing && !ctl.playing {
                break;
            }
        }
        let mut buffer = vec![0u8; frame_bytes];
        let read_result = read_frame(&mut stdout, &mut buffer);
        let stale = {
            let ctl = shared.lock_ctl();
            ctl.closed || ctl.generation != job.generation
        };
        if stale {
            break;
        }
        match read_result {
            Ok(ReadOutcome::Frame) => {
                let pts_ms = job.start_ms + (frame_index as f64) * 1000.0 / job.fps;
                let mut ctl = shared.lock_ctl();
                if ctl.closed || ctl.generation != job.generation {
                    break;
                }
                ctl.next_serial = ctl.next_serial.wrapping_add(1);
                let serial = ctl.next_serial;
                let frame = match Frame::from_strided_rgba(
                    job.width,
                    job.height,
                    stride,
                    pts_ms,
                    1000.0 / job.fps,
                    serial,
                    buffer,
                ) {
                    Ok(frame) => frame.with_generation(job.generation),
                    Err(error) => {
                        drop(ctl);
                        outcome = JobOutcome::Failed(format!("invalid decoded frame: {error}"));
                        break;
                    }
                };
                match shared.frames.push(frame) {
                    Ok(serial) => {
                        ctl.position_ms = pts_ms;
                        if !job.playing {
                            ctl.needs_frame = false;
                        }
                        drop(ctl);
                        frame_index += 1;
                        shared.emit(Event::FrameReady {
                            serial,
                            pts_ms,
                            width: job.width,
                            height: job.height,
                            stride,
                        });
                        if !job.playing {
                            break;
                        }
                    }
                    Err(FrameError::BufferClosed) => {
                        drop(ctl);
                        break;
                    }
                    Err(error) => {
                        drop(ctl);
                        outcome =
                            JobOutcome::Failed(format!("frame buffer rejected frame: {error}"));
                        break;
                    }
                }
                let target =
                    Duration::from_secs_f64(frame_index as f64 / (job.fps * job.rate));
                let mut ctl = shared.lock_ctl();
                let mut interrupted = false;
                loop {
                    if ctl.closed || ctl.generation != job.generation || !ctl.playing {
                        interrupted = true;
                        break;
                    }
                    let elapsed = wall_start.elapsed();
                    if elapsed >= target {
                        break;
                    }
                    let remaining = target - elapsed;
                    let (guard, _) = shared
                        .cv
                        .wait_timeout(ctl, remaining.min(Duration::from_millis(50)))
                        .unwrap_or_else(|e| e.into_inner());
                    ctl = guard;
                }
                drop(ctl);
                if interrupted {
                    break;
                }
            }
            Ok(ReadOutcome::Eof) => {
                outcome = JobOutcome::Eof;
                break;
            }
            Ok(ReadOutcome::Truncated) => {
                outcome = JobOutcome::Failed("ffmpeg produced a truncated frame".into());
                break;
            }
            Err(error) => {
                outcome = JobOutcome::Failed(format!("failed to read decoder output: {error}"));
                break;
            }
        }
    }

    let mut exit_success: Option<bool> = None;
    if let Some(mut child) = shared.take_child(job.generation) {
        if matches!(outcome, JobOutcome::Eof) {
            let deadline = Instant::now() + Duration::from_millis(500);
            loop {
                match child.try_wait() {
                    Ok(Some(status)) => {
                        exit_success = Some(status.success());
                        break;
                    }
                    Ok(None) => {
                        if Instant::now() >= deadline {
                            let _ = child.kill();
                            let _ = child.wait();
                            break;
                        }
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => {
                        let _ = child.kill();
                        let _ = child.wait();
                        break;
                    }
                }
            }
        } else {
            match child.try_wait() {
                Ok(Some(status)) => {
                    exit_success = Some(status.success());
                }
                _ => {
                    let _ = child.kill();
                }
            }
            let _ = child.wait();
        }
    }
    let stderr_text = stderr_thread
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    let detail = ffmpeg::summarize_stderr(&stderr_text);
    if matches!(outcome, JobOutcome::Eof) {
        if exit_success == Some(false) || (frame_index == 0 && !detail.is_empty()) {
            let message = if detail.is_empty() {
                "ffmpeg exited with an error".to_string()
            } else {
                format!("ffmpeg failed: {detail}")
            };
            outcome = JobOutcome::Failed(message);
        }
    }
    match outcome {
        JobOutcome::Stopped => {}
        JobOutcome::Eof => {
            if !job.playing {
                let mut ctl = shared.lock_ctl();
                if !ctl.closed && ctl.generation == job.generation {
                    ctl.needs_frame = false;
                }
            } else {
                let mut ctl = shared.lock_ctl();
                if ctl.closed || ctl.generation != job.generation {
                    return;
                }
                ctl.state = State::Ended;
                ctl.playing = false;
                ctl.needs_frame = false;
                if let Some(info) = ctl.info.as_ref() {
                    if info.duration_ms > 0.0 {
                        ctl.position_ms = info.duration_ms;
                    }
                }
                let position_ms = ctl.position_ms;
                drop(ctl);
                shared.emit(Event::Eof { position_ms });
                shared.emit(Event::StateChanged {
                    state: State::Ended.as_str().into(),
                });
                shared.cv.notify_all();
            }
        }
        JobOutcome::Failed(message) => {
            let message = if detail.is_empty() || message.contains(&detail) {
                message
            } else {
                format!("{message}: {detail}")
            };
            worker_fail(shared, job.generation, message);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_send_sync<T: Send + Sync>() {}

    #[test]
    fn public_types_are_send_and_sync() {
        assert_send_sync::<MediaEngine>();
        assert_send_sync::<FrameBuffer>();
        assert_send_sync::<Frame>();
    }

    #[test]
    fn default_config_and_state() {
        let config = PlayerConfig::default();
        assert_eq!(config.ffmpeg_bin, PathBuf::from("ffmpeg"));
        assert_eq!(config.fps, DEFAULT_FPS);
        assert_eq!(config.ring_capacity, 8);
        assert!(config.ffprobe_bin.is_none());

        let engine = MediaEngine::default();
        assert_eq!(engine.state(), State::Empty);
        assert_eq!(engine.duration_ms(), 0.0);
        assert_eq!(engine.dimensions(), None);
        assert_eq!(engine.position_ms(), 0.0);
        assert_eq!(engine.rate(), 1.0);
        assert_eq!(engine.volume(), 1.0);
        assert!(!engine.is_playing());
        assert!(engine.info().is_none());
        assert!(engine.source().is_none());
        assert!(engine.latest_frame().is_none());
    }

    #[test]
    fn unopened_engine_reports_invalid_state_events() {
        let engine = MediaEngine::with_defaults();
        assert_eq!(
            engine.play().unwrap_err(),
            PlayerError::InvalidState {
                action: "play",
                state: State::Empty
            }
        );
        assert_eq!(
            engine.pause().unwrap_err(),
            PlayerError::InvalidState {
                action: "pause",
                state: State::Empty
            }
        );
        assert_eq!(
            engine.seek(100.0).unwrap_err(),
            PlayerError::InvalidState {
                action: "seek",
                state: State::Empty
            }
        );
        assert_eq!(
            engine.stop().unwrap_err(),
            PlayerError::InvalidState {
                action: "stop",
                state: State::Empty
            }
        );
        assert!(engine.last_error().is_some());
        let events = engine.drain_events();
        assert_eq!(events.len(), 4);
        for event in events {
            match event {
                Event::Error { code, .. } => assert_eq!(code, "invalid_state"),
                other => panic!("unexpected event: {other:?}"),
            }
        }
    }

    #[test]
    fn rate_volume_validation_and_clamping() {
        let engine = MediaEngine::with_defaults();
        engine.set_rate(100.0).unwrap();
        assert_eq!(engine.rate(), MAX_RATE);
        engine.set_rate(0.001).unwrap();
        assert_eq!(engine.rate(), MIN_RATE);
        assert!(matches!(
            engine.set_rate(f64::NAN).unwrap_err(),
            PlayerError::InvalidArgument(_)
        ));
        assert_eq!(engine.rate(), MIN_RATE);

        engine.set_volume(0.5).unwrap();
        assert_eq!(engine.volume(), 0.5);
        engine.set_volume(99.0).unwrap();
        assert_eq!(engine.volume(), MAX_VOLUME);
        engine.set_volume(-3.0).unwrap();
        assert_eq!(engine.volume(), 0.0);
        assert!(matches!(
            engine.set_volume(f64::INFINITY).unwrap_err(),
            PlayerError::InvalidArgument(_)
        ));
        let errors = engine
            .drain_events()
            .into_iter()
            .filter(|event| matches!(event, Event::Error { .. }))
            .count();
        assert_eq!(errors, 2);
    }

    #[test]
    fn load_empty_source_and_missing_binary_fail_cleanly() {
        let engine = MediaEngine::with_defaults();
        assert!(matches!(
            engine.load("   ").unwrap_err(),
            PlayerError::InvalidArgument(_)
        ));
        assert_eq!(engine.state(), State::Empty);

        let missing = PlayerConfig::new().with_ffmpeg_bin("/nonexistent/waterfox-ffmpeg-missing");
        let engine = MediaEngine::new(missing);
        let error = engine.load("/tmp/does-not-exist.mp4").unwrap_err();
        match error {
            PlayerError::LoadFailed(message) => {
                assert!(message.contains("failed to run"), "message: {message}");
            }
            other => panic!("unexpected error: {other:?}"),
        }
        assert_eq!(engine.state(), State::Error);
        assert!(engine.info().is_none());
        assert!(engine.last_error().is_some());
        let states: Vec<String> = engine
            .drain_events()
            .into_iter()
            .filter_map(|event| match event {
                Event::StateChanged { state } => Some(state),
                _ => None,
            })
            .collect();
        assert_eq!(states, vec!["loading", "error"]);

        engine.stop().unwrap();
        assert_eq!(engine.state(), State::Stopped);
        assert_eq!(engine.play().unwrap_err(), PlayerError::NoSource);
    }

    #[test]
    fn close_is_idempotent_and_rejects_commands() {
        let engine = MediaEngine::with_defaults();
        engine.emit_error_event("protocol_error", "bad line");
        let first = engine.wait_event(Duration::from_secs(1)).unwrap();
        assert!(matches!(first, Event::Error { .. }));

        engine.close();
        engine.close();
        assert_eq!(engine.state(), State::Closed);
        assert!(engine.frame_buffer().is_closed());
        assert_eq!(engine.play().unwrap_err(), PlayerError::Closed);
        assert_eq!(engine.load("/tmp/a.mp4").unwrap_err(), PlayerError::Closed);
        assert_eq!(engine.stop().unwrap_err(), PlayerError::Closed);
        assert_eq!(
            engine.set_volume(f64::NAN).unwrap_err(),
            PlayerError::Closed
        );
        let remaining = engine.drain_events();
        assert!(remaining.contains(&Event::StateChanged {
            state: "closed".into()
        }));
        assert!(engine.wait_event(Duration::from_millis(10)).is_none());
    }

    #[test]
    fn event_queue_is_bounded_and_counts_drops() {
        let mut config = PlayerConfig::default();
        config.event_capacity = 2;
        let engine = MediaEngine::new(config);
        engine.emit_error_event("a", "1");
        engine.emit_error_event("b", "2");
        engine.emit_error_event("c", "3");
        assert_eq!(engine.pending_event_count(), 2);
        assert_eq!(engine.dropped_event_count(), 1);
        let events: Vec<Event> = engine.drain_events();
        assert_eq!(
            events,
            vec![
                Event::Error {
                    code: "b".into(),
                    message: "2".into()
                },
                Event::Error {
                    code: "c".into(),
                    message: "3".into()
                }
            ]
        );
    }

    #[test]
    fn read_frame_handles_partial_eof() {
        let mut reader = std::io::Cursor::new(vec![1u8, 2, 3]);
        let mut buffer = vec![0u8; 4];
        assert!(matches!(
            read_frame(&mut reader, &mut buffer).unwrap(),
            ReadOutcome::Truncated
        ));
        let mut reader = std::io::Cursor::new(vec![1u8, 2, 3, 4]);
        let mut buffer = vec![0u8; 4];
        assert!(matches!(
            read_frame(&mut reader, &mut buffer).unwrap(),
            ReadOutcome::Frame
        ));
        assert_eq!(buffer, vec![1, 2, 3, 4]);
        assert!(matches!(
            read_frame(&mut reader, &mut buffer).unwrap(),
            ReadOutcome::Eof
        ));
    }
}

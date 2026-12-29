//! Standalone engine-side media player service for Waterfox.
//!
//! The crate decodes a media source with an external FFmpeg subprocess into a
//! bounded ring of RGBA frames, exposes a thread-safe state machine and event
//! queue, and provides a JSON-lines control protocol for a privileged helper
//! bridge. It has no dependencies outside the Rust standard library.

mod ffmpeg;
mod frame;
mod player;
mod protocol;
pub mod ffi;

pub use ffi::{
    WaterfoxCustomFrameInfo, WaterfoxCustomPlayer, WaterfoxCustomPlayerConfig,
};

pub use frame::{
    Frame, FrameBuffer, FrameBufferStats, FrameError, FrameInfo, FrameSink,
    DEFAULT_MAX_FRAME_BYTES, MAX_FRAME_DIMENSION,
};
pub use player::{
    MediaEngine, MediaInfo, Player, PlayerConfig, PlayerError, State, DEFAULT_FPS, MAX_FPS,
    MAX_RATE, MAX_VOLUME, MIN_FPS, MIN_RATE,
};
pub use protocol::{Command, Event, ProtocolError};

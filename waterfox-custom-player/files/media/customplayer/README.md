# waterfox-custom-player

Engine-side Rust media player service foundation for Waterfox's engine-level
custom media replacement. The crate is standalone and has no dependencies
outside the Rust standard library, so it builds and tests offline.

This is deliberately not a WebExtension or content-script bridge. It is the
privileged media service that Gecko's decoder and presentation layers can call
directly (in process through a small C ABI, or out of process through the
JSON-lines helper binary). A desktop/browser shell can start the helper, send
control commands, and receive its own frames through a shared-memory frame
buffer later.

## Files

- `src/frame.rs` - `Frame`, `FrameInfo`, bounded `FrameBuffer` ring, `FrameSink`
  trait, layout validation, and synthetic-frame unit tests.
- `src/player.rs` - thread-safe `MediaEngine` (`Player` alias) state machine,
  bounded event queue, worker thread, FFmpeg subprocess lifecycle, and frame
  pacing.
- `src/ffmpeg.rs` - FFmpeg/ffprobe probing, decode command construction, and
  stderr capture. Probing falls back to parsing FFmpeg's input banner when
  ffprobe is unavailable.
- `src/protocol.rs` - dependency-free JSON parser/serializer and the typed
  line-delimited `Command` / `Event` protocol.
- `src/ffi.rs` and `include/waterfox_custom_player.h` - stable C ABI over
  `MediaEngine`/`FrameBuffer`, including panic-safe FFI boundaries and
  shared-memory-friendly frame acquisition.
- `src/main.rs` - `waterfox-custom-player` stdin/stdout JSON-lines bridge.
- `tests/ffi.rs` - C ABI tests for null/UTF-8 handling, lifecycle, frame
  acquisition, limits, and real FFmpeg playback.
- `tests/ffmpeg_integration.rs` - real FFmpeg integration tests; they skip
  cleanly with a message when no usable FFmpeg binary is found.
- `tests/jsonl_bridge.rs` - tests for the helper binary protocol and arguments.

## Engine model

`MediaEngine::new(PlayerConfig)` starts one worker thread. The worker owns the
FFmpeg decode subprocess and only runs while playback or a paused single-frame
scrub is requested.

- **States:** `empty`, `loading`, `ready`, `playing`, `paused`, `ended`,
  `stopped`, `closed`, `error`.
- **Decoding:** FFmpeg is spawned with `Command` arguments only (no shell) and
  writes `rawvideo`/`rgba` frames to stdout:
  `fps=<config>,scale=W:H:flags=bilinear`. Frames are read in fixed-size
  `width * height * 4` chunks and pushed into the bounded `FrameBuffer`.
- **Pacing:** playback is paced against wall clock at
  `fps * rate`; frame PTS remains on the media timeline
  (`start_ms + index * 1000 / fps`). Rate changes restart decoding at the
  current position with the new rate.
- **Bounds and cleanup:** frame dimensions are capped at `16384`, frame bytes
  at `max_frame_bytes` (default 64 MiB), the ring and event queue are bounded
  by capacity, and events are dropped oldest-first with a dropped counter when
  full. Every pause, seek, load/rate change, stop, close, error, and `Drop`
  kills and reaps the child process. A generation counter prevents stale
  worker output from overwriting a newer seek/load state.
- **Audio:** the current decoder is video-only (`-an`). Volume is validated,
  clamped to `0.0..=2.0`, stored, and exposed for the future audio pipeline.

### Defaults

| Setting | Default |
| --- | --- |
| FFmpeg binary | `ffmpeg` (`PlayerConfig::ffmpeg_bin`) |
| ffprobe binary | sibling `ffprobe`, or PATH `ffprobe` (`ffprobe_bin: None`) |
| Output FPS | `24.0` (clamped `1.0..=60.0`) |
| Output size | probed source size, or forced with `PlayerConfig::with_size` |
| Frame ring | capacity `8`, max frame `64 MiB` |
| Event queue | capacity `256` |
| Rate | clamped `0.25..=4.0` |
| Volume | clamped `0.0..=2.0` |

## Rust library API

```rust
use std::time::Duration;
use waterfox_custom_player::{Event, MediaEngine, PlayerConfig};

let config = PlayerConfig::new()
    .with_ffmpeg_bin("/usr/bin/ffmpeg")
    .with_fps(24.0)
    .with_ring_capacity(8);

let engine = MediaEngine::new(config);
let info = engine.load("/path/to/video.mp4")?;
engine.play()?;

if let Some(frame) = engine.wait_for_frame(0, Duration::from_secs(5)) {
    println!(
        "{}x{} stride {} pts {} serial {} bytes {}",
        frame.width(),
        frame.height(),
        frame.stride(),
        frame.pts_ms(),
        frame.serial(),
        frame.byte_len()
    );
    let mut destination = vec![0u8; frame.byte_len()];
    frame.copy_into(&mut destination)?;
}

engine.seek(1500.0)?;
engine.set_rate(1.5)?;
engine.set_volume(0.75)?;
engine.pause()?;
engine.play()?;
engine.stop()?;

while let Some(event) = engine.pop_event() {
    match event {
        Event::Loaded { width, height, duration_ms, .. } => {
            println!("loaded {width}x{height} {duration_ms}ms");
        }
        Event::FrameReady { serial, pts_ms, .. } => {
            println!("frame {serial} at {pts_ms}ms");
        }
        Event::StateChanged { state } => println!("state {state}"),
        Event::Eof { position_ms } => println!("eof at {position_ms}ms"),
        Event::Error { code, message } => eprintln!("error {code}: {message}"),
    }
}
```

`MediaEngine` is `Send + Sync`; control methods can be called from any thread.
Frames are immutable `Arc`-backed RGBA buffers. `FrameBuffer` can be cloned as a
handle and read independently of the engine (`latest`, `wait_for_frame`, `pop`,
`snapshot`, `stats`). `FrameSink` is the trait a future shared-memory or
DMA-BUF sink will implement instead of copying into process-local memory.

## C ABI / FFI

`include/waterfox_custom_player.h` exposes a C and C++ compatible `extern "C"`
API with ABI version macro/function `WATERFOX_CUSTOM_PLAYER_ABI_VERSION` /
`waterfox_custom_player_abi_version()` (currently `1`). The crate builds as
`rlib`, `staticlib`, and `cdylib`, so `cargo build --release` produces
`libwaterfox_custom_player.a` and `libwaterfox_custom_player.so` for linking
into Gecko or another embedder. It has no external dependencies.

```c
#include "waterfox_custom_player.h"

WaterfoxCustomPlayerConfig config = {0};
config.ffmpeg_bin = "/usr/bin/ffmpeg";
config.ring_capacity = 4;
config.max_width = 1920;
config.max_height = 1080;

WaterfoxCustomPlayer* player = waterfox_custom_player_create(&config);
if (!player) { /* invalid config/alloc failure */ }

if (waterfox_custom_player_load(player, "/path/to/video.mp4", NULL) != 0) {
  fprintf(stderr, "load: %s\n", waterfox_custom_player_last_error(player));
}
waterfox_custom_player_play(player);

WaterfoxCustomFrameInfo frame;
int32_t status = waterfox_custom_player_acquire_frame(player, &frame);
if (status == 1) {
  /* frame.data is packed RGBA, frame.data_len == stride * height */
  waterfox_custom_player_release_frame(player);
} else if (status < 0) {
  fprintf(stderr, "frame: %s\n", waterfox_custom_player_last_error(player));
}

waterfox_custom_player_pause(player);
waterfox_custom_player_seek(player, 1500.0);
waterfox_custom_player_set_rate(player, 1.5);
waterfox_custom_player_set_volume(player, 0.75);
waterfox_custom_player_stop(player);
waterfox_custom_player_close(player);
waterfox_custom_player_destroy(player);
```

- **Config:** `NULL` config or zero fields use defaults (`ffmpeg` binary,
  ring capacity `8`, no explicit maximum dimensions). `max_width`/`max_height`
  reject larger sources with `LOAD_FAILED`; ring capacity is clamped to
  `1..=4096`. `extra_args` in `load` is a trusted whitespace-separated list of
  FFmpeg input/global options inserted before `-i` (never passed through a
  shell); pass `NULL` or `""` for none.
- **Return codes:** `0` success; negative `WaterfoxCustomPlayerStatus` values
  map engine errors (`INVALID_ARGUMENT`, `INVALID_STATE`, `CLOSED`,
  `NO_SOURCE`, `LOAD_FAILED`, `DECODER_FAILED`, plus `FRAME_HELD` and
  `INTERNAL`). `waterfox_custom_player_state()` returns the
  `WaterfoxCustomPlayerState` enum; `state_name()` maps it to a static string.
- **Frame ring semantics:** the engine keeps a bounded ring of the most recent
  decoded frames (oldest evicted first). `acquire_frame` is non-blocking and
  returns the newest frame whose `serial` is greater than the last delivered
  serial. If several frames arrived since the previous call, intermediate
  frames are skipped and the serial gap indicates dropped frames. A seek
  filters out frames from older decode generations; `release_frame` is
  idempotent and safe with no held frame. Calling `acquire_frame` while a
  frame is held returns `FRAME_HELD`. On `0` or error, `out` is zeroed.
- **Pointer lifetimes:** an acquired frame is cloned/`Arc`-held by the handle,
  so `frame.data` stays valid until `release_frame` or `destroy`, even if the
  ring evicts it or playback is paused, seeked, stopped, or closed. Only one
  frame may be held per handle at a time. `last_error()` returns a non-null
  string (possibly empty) valid until the next call on the same handle or
  `destroy`.
- **Concurrency and safety:** all exported functions are panic-guarded with
  `catch_unwind` and never unwind across FFI; null pointers, invalid UTF-8,
  non-finite doubles, stale frames, and poisoned internal locks are handled
  safely. Control/query calls are internally synchronized and may be issued
  from multiple threads. Keep frame acquisition/release on one consumer
  thread, and do not call `destroy` or `close` concurrently with other calls
  on the same handle.

## JSON-lines helper protocol

Run the binary with no arguments (or `--ffmpeg`, `--ffprobe`, `--fps`,
`--width`, `--height`, `--ring-capacity`, `--event-capacity`; see `--help`).
It reads one JSON command per line on stdin and writes one JSON event per line
on stdout. Unknown/malformed commands produce an `error` event with code
`protocol_error`; engine operation failures produce `error` events with the
engine error code. `shutdown` or stdin EOF closes the player, releases the
child process and frame buffer, emits `state_changed: "closed"`, and exits 0.

Commands:

```json
{"cmd":"load","source":"/path/to/video.mp4"}
{"cmd":"play"}
{"cmd":"pause"}
{"cmd":"stop"}
{"cmd":"seek","position_ms":1500}
{"cmd":"set_rate","rate":1.5}
{"cmd":"set_volume","volume":0.75}
{"cmd":"shutdown"}
```

`"command"` is accepted as an alias for `"cmd"`, extra fields are ignored for
forward compatibility, and string fields support full JSON escaping. Events:

```json
{"event":"loaded","source":"/path/to/video.mp4","width":160,"height":120,"duration_ms":2000,"fps":24}
{"event":"frame_ready","serial":12,"pts_ms":458.333,"width":160,"height":120,"stride":640}
{"event":"state_changed","state":"playing"}
{"event":"eof","position_ms":2000}
{"event":"error","code":"load_failed","message":"failed to load media: ..."}
```

The JSON-lines stream carries frame metadata (`serial`, `pts_ms`, dimensions,
`stride`), not pixel payloads. The helper process owns a `FrameBuffer`; a
privileged embedder that needs pixels from another process will map the future
shared-memory frame region identified by the same `serial`/layout rather than
base64-encoding frames through JSON.

## Testing

From this directory:

```sh
cargo test
```

The unit tests use synthetic frames and protocol fixtures, so they need no
external tools. Integration tests look for FFmpeg via `WATERFOX_FFMPEG_BIN`,
`PATH`, `$HOME/.local/bin/ffmpeg`, and common system paths. They generate a
short `testsrc` MP4 with the built-in `mpeg4` encoder, decode it, and verify
`load`, `play`, `pause`, paused/playing `seek`, `set_rate`, `set_volume`, EOF,
replay, `stop`, bounded ring behavior, and timely drop/cleanup. If FFmpeg is
not available they print a skip line and pass.

## Gecko integration next steps

1. **Decoder module adapter:** add `CustomPlayerDecoderModule` under
   `dom/media/platforms/` implementing Gecko's `PlatformDecoderModule` and a
   `MediaDataDecoder` that maps `Init`, `Input(MediaRawData)`, `Flush`,
   `Drain`, `Decode`, and `Shutdown` onto the service. Initially keep the
   FFmpeg file/URL `load` path behind a capability flag; the full integration
   should move demuxing into Gecko (or feed compressed samples through a new
   sample-level command) so `MediaFormatReader`/MSE remain the source of truth
   for buffering, seeking and decrypting.
2. **FFI or helper transport:** the in-process C ABI in
   `include/waterfox_custom_player.h` already exposes the handle lifecycle,
   `load/play/pause/seek/set_rate/set_volume/stop/close`, non-blocking
   `acquire_frame`/`release_frame`, and state/position/duration/error queries
   over `MediaEngine`/`FrameBuffer`. The JSON-lines helper remains the
   out-of-process option. Keep untrusted content from choosing arbitrary
   FFmpeg protocols or `extra_args`; the embedder must enforce source
   allowlists and resource limits.
3. **Presentation/compositor:** wrap each frame as `VideoData` with
   `VideoInfo` and a `layers::Image`/`ImageContainer` (or `VideoBridge` /
   `KnowsCompositor` surface), forwarding `FrameInfo::pts_ms`, `duration_ms`,
   `serial`, and stride. Map frame wakeups to `MediaDataDecoder` output
   callbacks and `RequestVideoData` backpressure; detect dropped/skipped frames
   from `serial` gaps. For zero-copy later, add a shared-memory `FrameSink`
   implementation that backs ring slots with `memfd`/shared memory on Linux
   and exposes a serial-keyed mapping plus the same width/height/stride layout
   to the compositor (`DMABuf`/`SharedSurface`), replacing the current
   per-frame copy at the FFI boundary with mapped-slot acquire/release while
   preserving the C ABI's frame metadata and lifetime rules.
4. **State and audio:** map engine states and EOF to `HTMLMediaElement`
   readiness/ended/error transitions, map seek/rate/volume to `MediaDecoder`
   controls, and extend the worker with an audio decode path fed into Gecko's
   `AudioData`/`AudioSinkWrapper` (the current `-an` video-only decode and
   stored volume are the placeholder for that step).
5. **Build wiring:** once the adapter exists, add the crate to the appropriate
   Mozilla workspace/manifest (`moz.build`, workspace members, vendored
   dependencies) rather than keeping it standalone as it is in this change.

# Native MSE (Media Source Extensions) Platform Channel

Status: **native `rust_browser/mse` MethodChannel adapters, Dart controller
integration and a Dart Flutter frame surface (`NativeMseVideoSurface`) are
implemented for Android (platform `MediaPlayer` +
`MediaExtractor`/`MediaCodecList`/`MediaDrm` skeleton), Windows (Media
Foundation compile-guarded skeleton with temp-file accumulation and
`IMFSourceReader` lifecycle), Linux (runtime `dlopen` GStreamer `playbin`
pipeline with bus event pump, appsink decoded-frame bridge, temp-file
accumulation and FFmpeg external-key fallback signalling), and a Dart FFmpeg
fallback path. Only static checks, Kotlin/C++ syntax checks, and Dart mock
tests (unit + widget) have been run. Real device playback, Media3/ExoPlayer,
Windows SDK builds, Linux GStreamer runtime playback, audio output, hardware
video textures and DRM key injection remain external to this repository.**

The existing FFmpeg-backed `MsePlayerController` (`app/lib/media/mse_player.dart`)
is preserved unchanged as the fallback and default bridge controller. The
native path is opt-in through `NativeMseChannel` / `NativeMsePlayerController`
and the `createMseController` / `createMseControllerAsync` helpers.

## Channel protocol

Channel: `rust_browser/mse` (`StandardMethodCodec`, protocol version `1`).

Every Dart -> native call sends a map containing `protocolVersion: 1` plus the
method-specific fields below. Binary fields are sent as a `Uint8List`/byte list
(`bytes`) **and** as base64 (`base64`, plus `byteLength`); native plugins accept
byte arrays/lists, base64 strings, and (Windows) hex/base64 fallbacks for key
material.

| method | request args | response |
| --- | --- | --- |
| `probeCapabilities` | `{protocolVersion, forceRefresh?}` | capability map (see below) |
| `createSession` | `{protocolVersion, mime?, autoPlay?, sessionId?}` | `{ok, sessionId, mime, state, readyState, backend}` or session id string |
| `createSourceBuffer` | `{protocolVersion, sessionId, mime, encrypted?, sourceBufferId?}` | `{ok, sessionId, sourceBufferId/sbId, mime, encrypted}` |
| `appendBuffer` | `{protocolVersion, sessionId, sourceBufferId/sbId, bytes/base64/byteLength, mime?}` | append result map (`ok`, `bytesWritten`, `chunks`, `readyState`, `state`) |
| `addKey` | `{protocolVersion, sessionId, keyIdHex, keyHex, ivHex?}` | `{ok, injected, keyCount, encrypted?}` or fallback error |
| `removeRange` | `{protocolVersion, sessionId, sourceBufferId?, startSec, endSec}` | state map |
| `setDuration` | `{protocolVersion, sessionId, duration}` (also `durationSeconds`/`durationMs` sent) | state map |
| `endOfStream` | `{protocolVersion, sessionId, error?}` | state map |
| `play` / `pause` | `{protocolVersion, sessionId}` | `{ok, playing, playbackState, state, positionMs, durationMs}` |
| `seek` | `{protocolVersion, sessionId, positionMs}` (also `positionSeconds` sent) | state map |
| `getPosition` | `{protocolVersion, sessionId}` | `{positionMs, durationMs, state, playing, readyState}` |
| `getState` | `{protocolVersion, sessionId}` | state map (normalized into `MseState`) |
| `closeSession` | `{protocolVersion, sessionId}` | `{ok, sessionId, closed: true}` |
| `release` | `{protocolVersion}` | `{ok, released?}` |
| `takeVideoFrame` | `{protocolVersion, sessionId, consume?}` | `{ok, available, hasFrame, frameBridge, width, height, format, byteLength, bytesBase64, ptsMs, durationMs, frameSerial}` or `{available: false, hasFrame: false, frameBridge}` |
| `setVolume` | `{protocolVersion, sessionId, volume}` (finite `[0, 1]`) | state map with `volume` |
| `mute` | `{protocolVersion, sessionId, muted}` | state map with `muted` |

Native -> Dart notifications are method calls on the same channel:

| event method | args |
| --- | --- |
| `mseEvents` (Dart also accepts `mseEvent`) | `{protocolVersion, type, eventType?, sessionId?, sourceBufferId?, positionMs?, durationMs?, readyState?, bytesWritten?, chunks?, message?, code?, state?}` |

Event `type` values are normalized by Dart to `sourceopen`, `updateend`,
`error`, `ended`, `stateChanged`, `durationChanged`, `streamStart`, and
`position`; `stateChanged`/`state_changed`, `durationChanged`/
`duration_changed`, `streamStart`/`stream_start`, and
`positionChanged`/`position_changed` are accepted aliases. Malformed native
events are ignored; explicit `getState`/`getPosition` remains authoritative.
`NativeMseChannel.eventsFor('updateend' | 'ended' | 'error' | ...)` dispatches
filtered per-type events from the same events map, and `frameStream` /
`takeVideoFrame` expose decoded frames when the backend reports `frameBridge`.

### Capability map

`probeCapabilities` returns a map normalized by `NativeMseCapabilities`:

- `available`: honest native availability (probe success; on Windows requires
  SDK headers, successful `MFStartup` and `mfreadwrite.dll` source-reader
  export).
- `platform`: `android`, `windows`, `linux`, `macos`, `ios`, or `unknown`;
  `backend`: `android_mediaplayer`, `windows_media_foundation`,
  `linux_gstreamer`, `unavailable`, `error`, or a Dart boolean-probe platform
  fallback name. When a map probe omits `backend`, Dart derives
  `android_mediaplayer` / `windows_media_foundation` / `linux_gstreamer` from
  the platform (otherwise `native`).
- `supportsSourceBuffer`, `supportsPlayback`, `supportsSeek`,
  `supportsPositionEvents`, `supportsEncrypted`, `encryptedFallback`,
  `fallbackAvailable`, `supportsMediaDrm`, `supportsVideoSurface`,
  `media3Available`, `exoPlayerAvailable`.
- Linux additionally reports `frameBridge` / `supportsVideoFrameBridge` (true
  only when `libgstapp` appsink symbols resolve), `videoSink` (`appsink` or
  `none`), `gstreamerAppsink`, `eventPump` (bus polling symbols resolved),
  `supportsVolume`, and `maxVideoFrameBytes` (16 MiB) when the frame bridge is
  available. `supportsVideoSurface` remains `false`: frames are pulled as
  bounded base64 payloads rather than attached to a Flutter texture.
- `maxAppendBytes` (default 8 MiB), `maxSessionBytes` (default 64 MiB),
  `maxSourceBuffers` (default 8).
- `supportedMimeTypes` and `codecs`: normalized by
  `canonicalNativeMseMime` (case-insensitive, whitespace/quote tolerant);
  container-only entries such as `video/mp4` cover codec-qualified requests for
  the same container.
- `notes` / `reason`: human-readable honest status; `missingPlugin: true` is
  set when Dart catches `MissingPluginException` during probing.

Dart aliases accepted for compatibility: `platformName`/`platform_name`,
`implementation`/`adapterId`, `nativeAvailable`/`supported`/`supportsMse`,
snake_case equivalents of every flag, `maxBytesPerAppend`,
`bytesPerSession`-style aliases, `mimeTypes`/`supportedTypes`, and
`codecSupport`/`codec_support`.

Upon probe failure or a missing plugin, `NativeMseChannel.probeCapabilities`
never throws: it returns `NativeMseCapabilities.unavailable(...)` with honest
`reason`/`notes`, `missingPlugin`, and `fallbackAvailable`. Session operations
throw `NativeMseException` with stable codes (`MISSING_PLUGIN`, `DISPOSED`,
`INVALID_ARGS`, `PAYLOAD_TOO_LARGE`, `UNSUPPORTED`, `UNAVAILABLE`,
`KEY_INJECTION_UNSUPPORTED`, native error codes, `CHANNEL_ERROR`) and carry
`missingPlugin`, `details` and `fallbackAvailable` signals.

### Dart controller integration

- `MseControllerLike` and the FFmpeg-backed `MsePlayerController` remain in
  `app/lib/media/mse_player.dart`; their API and behavior are unchanged.
- `NativeMsePlayerController` (`app/lib/media/native_mse_channel.dart`)
  implements `MseControllerLike`. It probes capabilities, creates a native
  session and primary SourceBuffer, applies `mseEvents` into `MseState`, and
  supports append, `addKey`, source-buffer management, `removeRange`,
  `setDuration`, `endOfStream`, play/pause/seek/position/state, close and
  dispose.
- When the plugin is missing/unavailable, the MIME type is not supported, or
  initialization fails and `allowFallback` is true, it transparently delegates
  to `MsePlayerController` (or an injected `fallbackFactory`), exposes
  `usingFallback` / `backend == 'ffmpeg'` / `fallbackReason`, and forwards all
  controller calls. Set `allowFallback: false` to fail honestly instead.
- `createMseController(...)` returns a native controller with transparent
  FFmpeg fallback (`preferNative: false` returns the legacy concrete
  `MsePlayerController`). `createMseControllerAsync(...)` probes first and
  returns a concrete FFmpeg `MsePlayerController` immediately when native MSE
  is unavailable.
- `MsePlayerUi` / existing widgets require the concrete `MsePlayerController`
  (they consume its FFmpeg frame stream). `NativeMsePlayerController` exposes
  session state/position, `eventsFor`/`events`, `setVolume`/`setMuted`,
  `takeVideoFrame`/`lastFrame`/`frameStream`, and `startFramePolling`/
  `stopFramePolling` for Linux `frameBridge` frames.

### Dart Flutter frame surface (`app/lib/media/native_mse_surface.dart`)

- `NativeMseVideoSurface` accepts a `NativeMsePlayerController` (adapted via
  `NativeMseControllerSource`, which implements the narrow
  `NativeMseSurfaceSource` interface) or a custom `source`. While mounted it
  polls `takeVideoFrame(consume: true)` on a configurable interval (default
  40 ms) and also listens to `frameStream`, deduplicating frames by identity /
  positive `frameSerial`. Polling starts only while `frameBridge` is true, the
  controller is not using FFmpeg fallback, and the session is open.
- `NativeMseSurfaceImageController` converts frames to RGBA8888 and decodes
  them to `ui.Image` via async `ui.decodeImageFromPixels`, retiring the
  previous image after the next frame and disposing all images on dispose.
  Only one decode is in flight; at most one latest frame is queued, so stale
  frames are dropped (`framesDropped`) when decoding is slow.
- Frame conversion (`nativeMseBytesToRgba` / `nativeMseFrameToRgba`) is pure
  Dart/typed-data: RGBA/BGRA/ARGB/ABGR channel swizzles leave RGBA unchanged,
  I420/YV12/NV12 use BT.601 limited-range integer YUV→RGB (even dimensions
  required), and width/height/format/payload byte lengths are strictly
  validated (`FormatException` on invalid frames).
- Surface presentation uses a black background, `BoxFit.contain` by default
  (`BoxFit.cover` etc. configurable), and honest placeholders for initializing,
  waiting for the first frame, unavailable frame bridge, FFmpeg fallback,
  ended and error states. When no image is available no `RawImage` is painted.
- `NativeMsePlayerControls` overlays play/pause (or replay when ended), seek
  slider, position/duration text, mute toggle and volume slider, calling the
  controller's `play`/`pause`/`seek`/`setMuted`/`setVolume` methods with
  loading/error/ended indicators. `NativeMseVideoCard` combines the surface
  and controls; `MseVideoCard.native(controller: ...)` and
  `MseVideoCard.forController(controller: ...)` select it for
  `NativeMsePlayerController`, while `MseVideoCard` still renders the FFmpeg
  fallback `MsePlayerController` when `usingFallback` is true. `player_ui.dart`
  remains the FFmpeg player UI.
- `test/native_mse_surface_test.dart` covers direct-pixel and YUV known-value
  conversions, plane layouts, frame validation, placeholders/no-frame states,
  stream/polled frame→`RawImage` updates, latest-frame dropping, controls
  invoking fake/controller methods, polling cancellation on dispose, and
  `MseVideoCard.forController` selection.

## Capability matrix

| platform | native plugin | backend | available when | playback/rendering | encrypted MSE | fallback |
| --- | --- | --- | --- | --- | --- | --- |
| Android | `MsePlugin.kt` + `ExoPlayerMseController.kt`, registered in `MainActivity.configureFlutterEngine` | `android_mediaplayer` | plugin registered; `MediaCodecList` probing succeeds (probe reports available with codec list) | Appends chunks to per-session cache file; `MediaPlayer` progressive playback (audio/progressive state), `MediaExtractor` metadata probe; no Flutter video surface; Media3/ExoPlayer classes are only detected, not bundled | `addKey` attempts ClearKey `MediaDrm` key-set loading; otherwise throws `KEY_INJECTION_UNSUPPORTED` with FFmpeg external-key fallback signal | FFmpeg `MsePlayerController` via `NativeMsePlayerController` |
| Windows | `mse_plugin.cpp` + `flutter_window.*` + CMake | `windows_media_foundation` | compiled with `<mfapi.h>/<mfidl.h>/<mfreadwrite.h>/<mferror.h>/<wrl/client.h>` (`RUST_BROWSER_HAS_MF_MSE`), `MFStartup` succeeds, `mfreadwrite.dll!MFCreateSourceReaderFromURL` detected | Accumulates appended bytes into per-session `%TEMP%\rust_browser_mse` file and owns an `IMFSourceReader` lifecycle handle; play/pause/seek/position are state-only skeleton with no audio/video renderer or Flutter surface; metadata/codec support is conservative static list | `addKey` rejects with `KEY_INJECTION_UNSUPPORTED` and explicit FFmpeg external-key fallback details | FFmpeg `MsePlayerController` |
| Linux | `mse_plugin.h/.cc` registered in `my_application.cc` + CMake | `linux_gstreamer` | `dlopen` `libgstreamer-1.0.so.0` resolves `gst_init`/`gst_parse_launch`/state/query/seek/unref/bus/message/sample symbols (`libgstapp-1.0.so.0` appsink symbols gate `frameBridge`; `libgstpbutils-1.0.so.0` is an optional probe; `libavcodec`/`gst-launch-1.0`/`ffmpeg`/`ffplay` are probed for fallback reporting) | Accumulates appended bytes into a per-session temp file under system temp `rust_browser_mse/`; `play` creates a real GStreamer `playbin uri=file://...` pipeline with a `gst_bus` timer polling error/EOS/state/duration/stream-start events (`ended`, `error`, `stateChanged`, `durationChanged`, periodic `position`) and optional appsink `video-sink` (`sync=false`, `emit-signals=false`, `max-buffers=2`, `drop=true`); `takeVideoFrame` pulls RGBA/I420 frames bounded at 16 MiB; `setVolume`/`mute` map to playbin properties; Dart `NativeMseVideoSurface` renders pulled frames via `ui.decodeImageFromPixels` (RGBA swizzle + BT.601 I420/YV12/NV12 conversion, no hardware texture); when GStreamer playbin symbols are unavailable `available: false` and `play` returns `UNAVAILABLE` with FFmpeg fallback details; `frameBridge: false` when appsink is unavailable | `addKey` validates/stores 16-byte key ID/key and optional 8/16-byte IV per session, returns `stored: true, injected: false` with explicit `fallback: ffmpeg_external_keys`, `ffmpegExternalKeys`, `externalKeyFallback: true` (no GStreamer decryptor); `NativeMsePlayerController` surfaces `UnsupportedError` | FFmpeg `MsePlayerController` (`ffmpeg_external_keys` for encrypted MSE) |
| macOS / iOS / other | no plugin in this repo | unavailable -> FFmpeg in Dart | never via this channel | Dart fallback controller where engine supports it | Dart fallback | FFmpeg |

## Per-platform implementation

### Android (`MsePlugin.kt`, `ExoPlayerMseController.kt`, `MainActivity.kt`)

- `MsePlugin.register(flutterEngine, this)` creates the `rust_browser/mse`
  channel and is called from `MainActivity.configureFlutterEngine` alongside
  the existing WebView and CDM registrations; `cleanUpFlutterEngine` disposes
  `MsePlugin` first. Plugin methods run on a dedicated single-thread executor
  (`rust-browser-mse`); results and `mseEvents` are delivered on the Android
  main thread.
- `probeCapabilities` probes `MediaCodecList`, reports container/codec flags
  (`video.h264`, `video.hevc`, `video.vp8`, `video.vp9`, `video.av1`,
  `audio.aac`, `audio.opus`, `audio.vorbis`, `audio.flac`), Media3/ExoPlayer
  class presence, and `MediaDrm` Widevine/ClearKey scheme support honestly.
- Sessions create a unique temp file under the app cache directory
  (`rust_browser_mse/session-<uuid>.<mp4|webm>`) and append bytes with
  `FileOutputStream(..., true)`. `createSourceBuffer` validates MIME/ID and
  enforces per-session SourceBuffer limits. `appendBuffer` enforces per-append
  and session byte caps, emits `updateend`, and probes metadata on the first and
  every tenth chunk. `removeRange` trims tracked buffered ranges; `setDuration`
  and `endOfStream` update state and emit events; `getPosition`/`getState`
  reflect `MediaPlayer` progress where prepared.
- `addKey` validates 16-byte key IDs/keys (and 8/16-byte IVs) and attempts a
  ClearKey `MediaDrm` session + `provideKeyResponse` with a JSON Web Key
  license; on failure it throws `KEY_INJECTION_UNSUPPORTED` with
  `fallback: ffmpeg_external_keys`, `ffmpegExternalKeys: true`,
  `externalKeyFallback: true`, `fallbackAvailable: true` and `injected: false`.
  Actual CENC playback decryption attachment is not implemented.
- Security: strict MIME container/codec allowlist, 1..64 char session ID
  validation, no Dart-supplied paths, temp files created only in the app cache
  directory and deleted on close/release, 8 MiB append cap, 64 MiB session cap,
  8 SourceBuffers and 8 concurrent sessions, Disposed state rejects later calls.
  `MsePlugin.kt` never touches `java.io.File` directly (file I/O stays inside
  `ExoPlayerMseController.kt`).

### Windows (`mse_plugin.h`, `mse_plugin.cpp`, `flutter_window.h/.cpp`, `CMakeLists.txt`)

- `MsePlugin` is created in `FlutterWindow::OnCreate` after `RegisterPlugins`
  (alongside `CdmPlugin` and `WebView2Plugin`) and disposed first in
  `FlutterWindow::OnDestroy`; `mse_plugin.cpp` is listed in the runner
  `CMakeLists.txt`. Existing `mfplat.lib`/`mfuuid.lib`/`ole32.lib` links cover
  the guarded Media Foundation path; `mfreadwrite.dll` is loaded dynamically.
- Compile-time guard: `RUST_BROWSER_HAS_MF_MSE` is defined only when
  `<mfapi.h>`, `<mfidl.h>`, `<mfreadwrite.h>`, `<mferror.h>` and
  `<wrl/client.h>` are available. Without the guard, the plugin still compiles
  and registers the channel, detects `mfplat.dll!MFStartup` and
  `mfreadwrite.dll!MFCreateSourceReaderFromURL` exports dynamically, reports
  `available: false`, and returns `UNAVAILABLE` with FFmpeg fallback details for
  all session methods (probe and release always succeed).
- With the guard, COM/Media Foundation are initialized lazily on probe
  (`CoInitializeEx` + `MFStartup(MF_VERSION, MFSTARTUP_LITE)`), sessions
  accumulate appended bytes into per-session files under
  `%TEMP%\rust_browser_mse`, and each session owns an `IMFSourceReader`
  created with `MFCreateSourceReaderFromURL` when available. Play/pause/seek/
  position events update honest state only; there is no audio/video renderer,
  metadata probe, or Flutter surface attachment. `addKey` rejects with
  `KEY_INJECTION_UNSUPPORTED` and fallback details (no content key is stored).
- Security: same MIME/container/codec allowlist, session ID validation, no
  Dart-supplied paths, 8 MiB append cap, 64 MiB session cap, 8 SourceBuffers and
  8 concurrent sessions; temp files are deleted on close/release. Base64/hex
  parsing validates input and caps payload sizes. Protocol mismatch returns
  `UNSUPPORTED`; unknown methods return `NotImplemented`.

### Linux (`mse_plugin.h`, `mse_plugin.cc`, `my_application.cc`, `CMakeLists.txt`)

- `mse_plugin_new(messenger)` creates the `rust_browser/mse` channel and is
  called in `my_application_activate` alongside `webview_gtk_plugin_new` and
  `cdm_plugin_new`; `my_application_dispose` disposes it; `runner/CMakeLists.txt`
  adds `mse_plugin.cc` (existing `${CMAKE_DL_LIBS}` link covers `dlopen`).
- Runtime probing uses `dlopen`/`dlsym` for `libgstreamer-1.0.so.0` (required
  playback symbols: `gst_init`, `gst_parse_launch`, `gst_element_set_state`,
  `gst_element_get_state`, `gst_element_query_position`,
  `gst_element_query_duration`, `gst_element_seek_simple`, `gst_object_unref`,
  optional `gst_filename_to_uri`/`gst_version_string`; bus/message symbols
  `gst_element_get_bus`, `gst_bus_timed_pop_filtered`/`gst_bus_pop_filtered`,
  `gst_bus_set_flushing`, `gst_message_unref`,
  `gst_message_parse_error`/`state_changed`/`duration`,
  `gst_element_factory_make`, `gst_sample_*`, `gst_caps_get_structure`,
  `gst_structure_get_int/string`, `gst_buffer_map/unmap/get_size`, optional
  `gst_buffer_get_pts`/`duration`), optional `libgstapp-1.0.so.0`
  (`gst_app_src_push_buffer` plus `gst_app_sink_try_pull_sample` and appsink
  setters) and `libgstpbutils-1.0.so.0` (`gst_pb_utils_init`), plus
  `libavcodec.so.{62..58}` (`avcodec_version`) and `PATH` probes for
  `gst-launch-1.0`, `ffmpeg`, and `ffplay`. No GStreamer/FFmpeg development
  headers are required at build time.
- `probeCapabilities` reports `platform: "linux"`,
  `backend: "linux_gstreamer"`, honest `available` only when the GStreamer
  playbin symbols resolve, `gstreamerAvailable`/`gstreamerPlayback`,
  `gstreamerAppAvailable`, `gstreamerPbUtilsAvailable`, `gstreamerLaunch`,
  `gstreamerDecryptor: false`, `frameBridge`/`supportsVideoFrameBridge`
  (true only when all appsink/sample/map symbols resolve; false otherwise),
  `videoSink` (`appsink` or `none`), `gstreamerAppsink`, `eventPump`,
  `supportsVolume`, `maxVideoFrameBytes: 16 MiB` when frame bridge is
  available, `ffmpegAvailable`/`ffmpegExternalKeys` (`libavcodec` or
  `ffmpeg`/`ffplay` found), `supportsEncrypted: false`, `encryptedFallback:
  true`, `externalKeyFallback: true`, `fallbackAvailable: true`,
  `tempFileAccumulation: true`, `playbackSurfaceAttached: false`,
  `maxAppendBytes: 8 MiB`, `maxSessionBytes: 64 MiB`, `maxSourceBuffers: 8`,
  `maxSessions: 8`, static MIME/codec list when available, and honest
  `notes`/`reason`.
- Sessions create a unique temp file `session-<sessionId>-<pid>-<n>.mp4|webm`
  inside `<system temp>/rust_browser_mse` (directory mode `0700`, files
  `0600`). `appendBuffer` parses `bytes` (`Uint8List`/list/base64 fallback,
  8 MiB cap, 64 MiB session cap) and writes it with an `O_APPEND` temp fd;
  `createSourceBuffer` enforces MIME/ID and 8 SourceBuffer limit.
- `play` lazily creates a `playbin uri=file://...` GStreamer pipeline via
  `gst_parse_launch`, attaches a per-pipeline `GstBus` and (when appsink
  symbols resolve) an appsink configured with `sync=false`,
  `emit-signals=false`, `max-buffers=2`, `drop=true` as the playbin
  `video-sink`; `autoaudiosink` remains the default audio sink. A GLib timer
  (`g_timeout_add`, 50 ms, removed in `mse_plugin_dispose`) polls the bus with
  `gst_bus_timed_pop_filtered`/`gst_bus_pop_filtered` and emits `mseEvents`:
  `error` (code `GSTREAMER_ERROR`) on bus errors, `ended` on EOS,
  `stateChanged` on pipeline state/stream-start transitions, `durationChanged`
  on duration messages, and periodic `position` (about 250 ms) while playing.
  A `std::mutex` guards plugin/session/pipeline state across channel calls and
  timer ticks; buses, appsinks, and pipelines are unreferenced and frames
  cleared on close/release/dispose.
- `pause`, `seek` (`gst_element_seek_simple`, TIME format), and
  `getPosition`/`getState` use GStreamer query APIs when a pipeline exists; if
  the GStreamer runtime is unavailable or pipeline/state creation fails, `play`
  returns `UNAVAILABLE` with explicit fallback details (`fallback: "ffmpeg"`,
  `ffmpegFallback: true`, `ffmpegExternalKeys`, `fallbackAvailable: true`).
  `setVolume` writes playbin `volume` (`[0, 1]`) and `mute` writes playbin
  `mute`; both are stored per session and reapplied when a pipeline is
  created. The native plugin attaches no Flutter video surface
  (`playbackSurfaceAttached: false`); Dart `NativeMseVideoSurface` renders
  pulled frame-bridge frames.
- Frame bridge: while a pipeline with an appsink exists, the timer pulls up to
  four queued samples with `gst_app_sink_try_pull_sample(..., 0)`, maps the
  buffer, reads caps `width`/`height`/`format` and keeps only the latest
  RGBA/BGRA/ARGB/ABGR/I420/YV12/NV12 frame (even dimensions for I420). Sample
  payloads larger than 16 MiB or dimensions over 8192 are dropped. Dart
  `takeVideoFrame(sessionId, consume?)` returns the latest frame as
  `bytesBase64` with `ptsMs`/`durationMs`/`frameSerial`; `NativeMseFrame`
  validates format, dimensions, base64 and exact payload byte length.
  `NativeMsePlayerController` exposes `takeVideoFrame`/`pollFrame`,
  `lastFrame`, `frameStream`, and `startFramePolling`/`stopFramePolling`.
  When appsink is unavailable `takeVideoFrame` returns `available: false,
  hasFrame: false, frameBridge: false` without claiming a frame. Dart
  `NativeMseVideoSurface`/`NativeMseVideoCard` consume the bridge by polling
  `takeVideoFrame`, converting RGBA/BGRA/ARGB/ABGR or I420/YV12/NV12 payloads
  to RGBA in pure Dart and decoding them to `ui.Image` for painting; frames
  still cross the MethodChannel as base64 text each poll.
- `addKey` validates 16-byte key IDs/keys and optional 8/16-byte IVs from hex,
  stores them per session (never logged and never returned in state), and
  responds `ok: true, stored: true, injected: false, keyCount, encrypted: true,
  decryptorAvailable: false, fallback: "ffmpeg_external_keys",
  ffmpegExternalKeys, externalKeyFallback: true, fallbackAvailable: true`
  with a clear reason. Dart `NativeMsePlayerController.addKey` converts that
  `injected: false` fallback into `UnsupportedError` while
  `NativeMseChannel.addKey` callers can inspect the stored key count/fallback.
- Security: strict MIME container/codec allowlist, session ID validation
  (`[A-Za-z0-9_-]{1,64}`), no Dart-supplied paths, temp files under the system
  temp `rust_browser_mse` directory only, mode `0600` temp files, deleted on
  close/release/dispose with empty-directory cleanup, 8 MiB append cap, 64 MiB
  session cap, 8 SourceBuffers, 8 concurrent sessions, `DISPOSED` rejects later
  calls, protocol mismatch returns `UNSUPPORTED`, unknown methods return
  `NotImplemented`. No key material is logged.

## Security considerations

- **Input validation:** all native plugins enforce MIME container/codec
  allowlists (`video/mp4`, `audio/mp4`, `video/webm`, `audio/webm` with known
  codec tokens), finite range/duration checks, positive SourceBuffer IDs and
  session ID syntax. Dart also validates before invoking.
- **Resource limits:** 8 MiB per append (Dart and native), 64 MiB per session,
  8 SourceBuffers per session and 8 concurrent sessions. Decoded video frames
  are bounded to 16 MiB and 8192 px per dimension; base64 payloads and
  `NativeMseFrame` decoding enforce the same cap. Key material is validated as
  16-byte hex on both Dart and native sides and never logged.
- **Filesystem isolation:** native code never accepts a Dart-supplied path.
  Android files live only in the app cache directory; Windows files live only
  in `%TEMP%\rust_browser_mse`; Linux files live only in the system temp
  directory's `rust_browser_mse` folder; all are deleted on close/release.
- **Encrypted media:** raw key injection is not implemented on Windows/Linux
  (Linux validates and stores parsed keys but returns an explicit
  `ffmpeg_external_keys` fallback signal) and is best-effort ClearKey
  `MediaDrm` loading on Android; failures return explicit fallback signals so
  Dart falls back to the existing FFmpeg external-key MSE path instead of
  pretending decryption succeeded.
- **Lifecycle:** channels are disposed with engine cleanup; late calls return
  `DISPOSED`/`NotImplemented` rather than crashing.

## Limitations / verification

- **No real native playback verification:** only Dart mock tests, Dart
  analyzer, Kotlin static compilation of `MsePlugin.kt` +
  `ExoPlayerMseController.kt` with cached compiler/jars, `g++` syntax checks
  of `mse_plugin.cpp` against Windows/Flutter/MF stubs, and `g++ -std=c++14
  -Wall -Werror -fsyntax-only` checks of Linux `mse_plugin.cc`,
  `cdm_plugin.cc`, and `my_application.cc` against Flutter Linux/GTK3 headers
  and `check_mse_plugins.sh` static checks were run. No Gradle build, Android
  device run, Windows SDK build, Linux release build, live GStreamer pipeline
  playback, appsink frame bridge runtime capture, audio output or real DRM
  license flow was performed. The signature/ABI declarations for GStreamer
  bus/message/appsink/sample calls are resolved dynamically and have not been
  exercised against a live GStreamer runtime in this environment.
- Android uses progressive `MediaPlayer` on an accumulated temp file; it is
  not a true incremental MSE SourceBuffer implementation and has no ExoPlayer/
  Media3 dependency. Video frames are not attached to Flutter (`supportsVideoSurface: false`);
  playback state/position is the primary signal.
- Windows is an honest compile-guarded Media Foundation skeleton: no renderer,
  surface, metadata extraction or encrypted MSE; `IMFSourceReader` is owned but
  not decoded into frames.
- Linux is a runtime-`dlopen` GStreamer integration: `playbin` is genuinely
  parsed and state transitions/seek/position/duration/volume/mute are attempted
  when the symbols resolve, and the GLib bus timer emits `ended`/`error`/
  `stateChanged`/`durationChanged`/`position` events while an appsink pulls
  decoded frames into a bounded base64 bridge. No GStreamer CDM decryptor is
  bundled, there is no hardware video surface/texture or GPU YUV shader
  conversion (frames are returned in the negotiated format, base64-transfered
  over the MethodChannel and converted by Dart `NativeMseVideoSurface` into
  `ui.Image` frames), audio uses playbin's default `autoaudiosink`, and
  playback failures return `UNAVAILABLE` with FFmpeg fallback details. Without
  GStreamer symbols the plugin still supports temp-file state methods if
  invoked directly but advertises `available: false` and `frameBridge: false`
  and `play` fails honestly; normal Dart callers transparently use the FFmpeg
  `MsePlayerController`.
- Frame rendering limits: no real GStreamer decoded frames were available in
  this environment, so `NativeMseVideoSurface` is verified with synthetic
  RGBA/YUV frames in widget/unit tests only. Each 640×360 RGBA frame is ~900 KiB
  before base64 (~1.2 MiB over the channel), so the surface polls at 40 ms by
  default, keeps only the latest pending frame and drops stale frames when
  `decodeImageFromPixels` is slow; a native texture / zero-copy appsink path
  remains future work.
- The EME/MSE JS bridge (`eme_mse_bridge.dart`) still defaults to the FFmpeg
  `MsePlayerController`; pass `NativeMsePlayerController` / `createMseController`
  as the bridge's `mseControllerFactory` to opt in. `MseVideoCard.native` /
  `MseVideoCard.forController` select `NativeMseVideoCard` for native frame
  bridge playback and keep the FFmpeg `MseVideoCard` for `MsePlayerController`
  / native fallback; `MsePlayerUi` itself still requires the concrete FFmpeg
  `MsePlayerController`.
- `appendBuffer` emits `updateend`; `sourceopen` is emitted at session creation
  (Dart may observe it after `createSession`, or rely on `getState`).
  `changeType` is not part of protocol v1 (Dart throws `UnsupportedError`),
  matching the union of native support.

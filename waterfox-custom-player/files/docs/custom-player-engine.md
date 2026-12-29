# Waterfox Custom Player Engine (source-level, no extension bridge)

Status: milestones 1-2 + source-level custom UI complete on branch
`waterfox-custom-player`. The UI uses Waterfox's native Gecko media engine
(decoder/MSE/EME/CDM/hardware decode). The Rust engine path remains opt-in
behind `media.waterfox.custom-player.engine.enabled` (default false) and is
kept as a sidecar/experimental decoder backend.

## Goal

Replace Waterfox's media playback *engine path* for video (and eventually audio)
with a custom media engine and custom player UI declared in browser/Gecko source
code, not via a WebExtension or content-script overlay.

## Why source-level engine work

Firefox/Waterfox's media stack is split across:

- DOM API and element state: `dom/media/mediaelement/HTMLMediaElement.{h,cpp}`
- Playback pipeline: `dom/media/MediaDecoder.cpp`,
  `dom/media/MediaDecoderStateMachine.cpp`, `dom/media/MediaFormatReader.{h,cpp}`
- Decoder selection/factory: `dom/media/platforms/PDMFactory.cpp`,
  `dom/media/platforms/PlatformDecoderModule.{h,cpp}`
- Decoder backends: `dom/media/platforms/ffmpeg/`, `agnostic/`, platform PDMs
- MSE: `dom/media/mediasource/` (`MediaSource`, `SourceBuffer`,
  `TrackBuffersManager`)
- EME/CDM: `dom/media/eme/` plus Gecko Media Plugin (GMP) CDM processes
- Frame delivery/compositing: `VideoFrameContainer` / `ImageContainer` / layers
- UA video controls: `toolkit/content/widgets/videocontrols.js` and
  `videocontrols.css` (loaded by `toolkit/actors/UAWidgetsChild.sys.mjs`)
- Picture-in-Picture: `toolkit/actors/PictureInPictureChild.sys.mjs`,
  `toolkit/components/pictureinpicture/`

An engine-level replacement hooks these C++/JS platform layers. It does not use
`browser.contentScripts` or runtime message bridges to fake a player overlay.

## Target architecture (phases)

### Phase 1 — Engine selection hook (this milestone)

- Pref `media.waterfox.custom-player.engine.enabled` (default false) in
  `modules/libpref/init/StaticPrefList.yaml`.
- `dom/media/platforms/customplayer/CustomPlayerDecoderModule.{h,cpp}`:
  a `PlatformDecoderModule` that owns the custom engine bridge. Milestone 1
  temporarily wraps the existing FFmpeg decoder module so the selection path is
  live without breaking playback.
- `dom/media/platforms/PDMFactory.cpp` selects this module first on FFmpeg
  paths when the pref is enabled.

### Phase 2 — Rust custom media engine service

`media/customplayer/` standalone Rust crate (implementation in progress, 34 tests passing):

- FFmpeg subprocess decode with bounded RGBA frame ring/event queue
- play/pause/seek/rate/volume/stop/close state machine and generation-gated cleanup
- dependency-free JSON-lines IPC protocol (`waterfox-custom-player` bin)
- frame sink/ring abstraction ready for shared-memory backing
- tests with synthetic frames and FFmpeg testsrc clips; clean skip if ffmpeg absent
- next: C ABI/shared-memory bridge for Gecko `MediaDataDecoder`, compressed-sample/MSE input, audio decode/sink, `VideoData`/`ImageContainer` output

### Phase 3 — Gecko decoder bridge and presentation

- Implement a real `MediaDataDecoder` in `dom/media/platforms/customplayer/`
  that sends compressed samples/metadata to the Rust engine and returns
  `VideoData`/`AudioData` frames to `MediaFormatReader`.
- Keep Waterfox's `HTMLMediaElement` API, MSE `SourceBuffer`, and EME/GMP CDM
  semantics intact.
- Route output frames into `VideoFrameContainer`/compositor or a dedicated
  custom player surface.

### Phase 4 — Forced custom player UI (implemented source-level)

- Added `WaterfoxCustomPlayerImplWidget` to
  `toolkit/content/widgets/videocontrols.js` and styles in
  `toolkit/themes/shared/media/waterfox-player.css` (packaged in
  minimal-toolkit.jar).
- Enabled via `media.waterfox.custom-player.ui.enabled` (default true, forwarded
  to UAWidgetsChild): every `<video>` uses the custom overlay regardless of the
  page's `controls` attribute; audio keeps existing controls.
- UC/ReVanced-style overlay: center big play/pause with ±10s buttons, double-tap
  left/right seek, double-tap center fullscreen, buffered/seek bar with
  progress, time display, row controls (±10s, mute, volume, speed menu
  0.5x-2x, PiP, fullscreen), auto-hide 2.2s while playing, toast for skips.
- Browser UA widget / source code only (no WebExtension/content-script bridge).
- Site-provided custom JS players (e.g. YouTube) still may draw their own
  overlays on top unless intercepted at browser actor/MSE level.
- Protected EME content keeps using licensed Gecko CDM/GMP; FFmpeg alone cannot
  replace Widevine/FairPlay/PlayReady decryption.

## Hard constraints

- Official Waterfox 153.9 ESR source tree; Mozilla build system (`./mach`).
- Full browser build requires a large toolchain/disk/time; milestone patches are
  kept small and reviewable.
- No WebExtension/content-script bridge for the engine replacement.

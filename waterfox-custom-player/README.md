# Waterfox Custom Player Engine (source-level fork work)

This directory mirrors the Waterfox source-level work (no WebExtension or
content-script bridge) onto a branch of this repo.

## Base Waterfox source

- Repository: `https://github.com/BrowserWorks/waterfox`
- Branch: `current`
- Base commit: `8e8a8db58a0c24f9da32b15b9927dba048a80dfe` (Waterfox 153.9.0esr)
- Working branch name used locally in Waterfox: `waterfox-custom-player`

## Waterfox commits

1. `6c3cdc4707` — Add Waterfox custom player engine milestone 1: PDM selection hook and Rust media engine crate
2. `a19de3f216` — Add custom player C ABI/FFI frame ring and MediaDataDecoder video adapter wrapper
3. `43aa90b99d` — Add UC/ReVanced-style source-level custom video player UI for Waterfox
4. `3841b33293` — Split custom player prefs: enable UC UI by default, keep Rust engine opt-in

A combined mailbox patch is provided at:

- `waterfox-custom-player/patches/waterfox-custom-player.patch`

## Applying to a Waterfox checkout

```bash
git clone --depth 1 --single-branch --branch current https://github.com/BrowserWorks/waterfox.git
cd waterfox
git checkout -b waterfox-custom-player
git am /path/to/waterfox-custom-player/patches/waterfox-custom-player.patch
# Note: Waterfox also requires its l10n submodule for configure/build:
git -c url.https://github.com/BrowserWorks/l10n.git.insteadOf=git@github.com:BrowserWorks/l10n.git \
  submodule update --init --depth 1 waterfox/browser/locales
```

The `files/` directory contains the exact modified/new files as a convenient
overlay copy.

## What is included

### Rust engine crate (`media/customplayer`)

`waterfox-custom-player` standalone std-only crate:

- FFmpeg subprocess decoder with bounded RGBA frame ring
- playback state machine: load/play/pause/seek/rate/volume/stop/close
- dependency-free JSON-lines control protocol binary
- stable C ABI (`include/waterfox_custom_player.h`): create/destroy/load/play/
  pause/seek/set_rate/set_volume/acquire_frame/release_frame/state/last_error
- frame lifetime/serial/generation safety across seek/stop/close
- 34 tests pass (`cargo test`), including real FFmpeg clip tests; safe skip if
  ffmpeg is unavailable
- C/C++ header compile and cdylib link smoke test verified

### Gecko/Waterfox source integration

- `modules/libpref/init/StaticPrefList.yaml`:
  - `media.waterfox.custom-player.ui.enabled` (default true, mirrored): UC-style custom video UI using Gecko's native media stack.
  - `media.waterfox.custom-player.engine.enabled` (default false, mirrored): opt-in experimental Rust custom decoder/PDM path; off by default so MSE/EME/CDM and hardware decode remain on the native Gecko stack.
- `dom/media/platforms/customplayer/CustomPlayerDecoderModule.{h,cpp}`:
  `PlatformDecoderModule` named `WaterfoxCustomPlayer`, wrapping the FFmpeg
  decoder module and selected first on all FFmpeg PDM paths (RDD, Utility,
  Content, Default) when the pref is enabled.
- `dom/media/platforms/customplayer/CustomPlayerVideoDecoder.{h,cpp}`:
  `MediaDataDecoder` video adapter wrapping the inner decoder and marking the
  future Rust FFI decode/shared-frame attachment points.
- `dom/media/platforms/PDMFactory.cpp`, `PlatformDecoderModule.h`,
  `dom/media/platforms/moz.build` wiring/build registration.
- `toolkit/content/widgets/videocontrols.js`:
  `WaterfoxCustomPlayerImplWidget` — browser UA widget custom controls for
  every `<video>` when `media.waterfox.custom-player.ui.enabled` is enabled, regardless of `controls` attr;
  center play/pause + ±10s, double-tap skip, buffered/seek bar, time, mute,
  volume, speed menu (0.5x-2x), PiP, fullscreen, auto-hide, skip toast. No
  extension/content-script bridge.
- `toolkit/themes/shared/media/waterfox-player.css` (+ packaged in
  `minimal-toolkit.jar.inc.mn`) and pref forwarding in
  `toolkit/actors/UAWidgetsChild.sys.mjs`.

### Design docs

- `files/docs/custom-player-engine.md` (and in the patch) describes the
  engine-level architecture, MSE/EME constraints, and phase plan.

## Build status in this environment

- Rust crate: `cargo test` passes (39 tests, including FFmpeg integration).
- Waterfox configure: succeeds after bootstrapping Clang/sysroot toolchains and
  initializing the `waterfox/browser/locales` l10n submodule.
- Full Waterfox build: succeeds with sccache disabled and the
  `CustomPlayerVideoDecoder::Shutdown()` return type fixed to the global
  `RefPtr<ShutdownPromise>` API (`Waterfox 153.9.0esr`).
- Custom player UI verified in the built browser: works for `<video>` without a
  `controls` attribute; play/pause, ±10s seek, speed menu, mute/volume, custom
  CSS and UA-widget shadow DOM all pass the automated test.
- Custom decoder pref verified: `WaterfoxCustomPlayer` wraps the FFmpeg decoder
  module and playback succeeds.
- Every non-preview `<video>` uses the Waterfox custom player UI, including
  YouTube and Pornhub; site-owned control layers are hidden so the browser
  player is the single visible control surface. Verified on real YouTube and
  Pornhub video pages, including playback via the custom controls.
- Automatic fallback: if custom playback fails (media error or no progress
  after play), the custom UI hides itself and restores the site’s own controls
  (or native controls for standalone videos).
- Custom player icons use `context-fill` with theme-aware CSS variables for
  light/dark and high-contrast modes.
- Browser UI defaults keep the standard top tab strip while exposing the
  left sidebar tools rail.
- Added a distinct "Waterfox Aurora" chrome theme: gradient glass toolbox,
  rounded pill tabs with accent glow, floating rounded address bar, custom
  toolbar buttons, rounded sidebar cards, and high-contrast fallbacks.
- Extended Aurora styling to the new-tab/homepage, settings (`about:preferences`),
  and other in-content pages (`about:addons`, downloads, info pages) with
  matching gradient backgrounds, glass cards, rounded controls, and accent colors.
- JS syntax of `videocontrols.js` was checked with `node --check`.

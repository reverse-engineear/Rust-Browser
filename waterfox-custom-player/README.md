# Waterfox Custom Player Engine (source-level fork work)

This directory mirrors the Waterfox source-level work (no WebExtension or
content-script bridge) onto a branch of this repo.

## Base Waterfox source

- Repository: `https://github.com/BrowserWorks/waterfox`
- Branch: `current`
- Base commit: `8e8a8db58a0c24f9da32b15b9927dba048a80dfe` (Waterfox 153.9.0esr)
- Working branch name used locally in Waterfox: `waterfox-custom-player`

## Waterfox commits

1. `264745afe6` — Add Waterfox custom player engine milestone 1: PDM selection hook and Rust media engine crate
2. `4491e8cc37` — Add custom player C ABI/FFI frame ring and MediaDataDecoder video adapter wrapper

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

- `modules/libpref/init/StaticPrefList.yaml`: new pref
  `media.waterfox.custom-player.enabled` (default false, mirrored).
- `dom/media/platforms/customplayer/CustomPlayerDecoderModule.{h,cpp}`:
  `PlatformDecoderModule` named `WaterfoxCustomPlayer`, wrapping the FFmpeg
  decoder module and selected first on all FFmpeg PDM paths (RDD, Utility,
  Content, Default) when the pref is enabled.
- `dom/media/platforms/customplayer/CustomPlayerVideoDecoder.{h,cpp}`:
  `MediaDataDecoder` video adapter wrapping the inner decoder and marking the
  future Rust FFI decode/shared-frame attachment points.
- `dom/media/platforms/PDMFactory.cpp`, `PlatformDecoderModule.h`,
  `dom/media/platforms/moz.build` wiring/build registration.

### Design docs

- `files/docs/custom-player-engine.md` (and in the patch) describes the
  engine-level architecture, MSE/EME constraints, and phase plan.

## Build status in this environment

- Rust crate: `cargo test` passes (34 tests).
- Waterfox configure: succeeds after bootstrapping Clang/sysroot toolchains and
  initializing the `waterfox/browser/locales` l10n submodule.
- Full Waterfox build: started with the Mozilla build system; stopped during
  the Rust workspace build at `firefox-on-glean` under the local sccache setup
  (direct rustc invocation of the same command succeeded; needs sccache/build
  environment cleanup in a full build host). The customplayer C++ files were
  not reached because the Rust stage failed first.

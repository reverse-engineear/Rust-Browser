# Release packaging

Scripts and templates under `scripts/` and `packaging/` turn built Flutter
bundles into distributable artifacts under `dist/`. All scripts are idempotent
and safe to re-run; Linux/Android support dry-run modes.

## Artifacts overview

| Platform | Script | Outputs under `dist/` |
| --- | --- | --- |
| Linux | `scripts/package_linux.sh` | `rust-browser-<ver>-linux-<arch>-portable.tar.gz`, `rust-browser-<ver>-linux-<arch>.AppDir/`, optional `.AppImage`, optional `rust-browser_<ver>_<deb-arch>.deb` (or `.deb-tree/`), `SHA256SUMS-linux-<arch>` |
| Windows | `scripts/package_windows.ps1` | `rust-browser-<ver>-windows-x64.zip`, `SHA256SUMS-windows-x64`, `msix/` config + payload (+ `.msix` if `makeappx.exe` exists), `wix/` template + payload |
| Android | `scripts/package_android.sh` | `rust-browser-<ver>-android-arm64-v8a.apk`, optional `rust-browser-<ver>-android-arm64-v8a.aab`, `SHA256SUMS-android-arm64-v8a` |

Version comes from `app/pubspec.yaml` (upstream portion before `+build`).
Linux architecture is detected from the ELF header of `rust_browser`
(`x64`/`amd64` or `arm64`). Debian metadata uses `Architecture: amd64` or
`arm64` and `Depends: libgtk-3-0, ffmpeg`.

## Linux

Prerequisites: a release bundle built with `cd app && flutter build linux
--release --no-pub`, plus `libwebengine.so` staged in the bundle's `lib/`
directory. If `libwebengine.so` is missing, the packager tries
`engine/target/release/libwebengine.so` and verifies its ELF machine matches
`rust_browser`.

```bash
# build + stage engine (normal flow)
cargo build --release --manifest-path engine/Cargo.toml
(cd app && flutter build linux --release --no-pub)
cp engine/target/release/libwebengine.so app/build/linux/*/release/bundle/lib/

# inspect without writing
scripts/package_linux.sh --help
scripts/package_linux.sh --dry-run

# package (auto-detects app/build/linux/*/release/bundle/rust_browser)
scripts/package_linux.sh
scripts/package_linux.sh --bundle app/build/linux/x64/release/bundle

# skip FFmpeg copying
BUNDLE_FFMPEG=0 scripts/package_linux.sh
```

What is produced:

- **Portable `.tar.gz`**: Flutter layout (`rust_browser`, `lib/`, `data/`,
  `lib/libwebengine.so`), bundled `bin/ffmpeg` + `bin/ffprobe` when found on
  `PATH`, a `rust-browser` launcher that prepends `<bundle>/bin` to `PATH` and
  sets `WEBENGINE_LIB`, plus `rust-browser.desktop`, `rust-browser.svg`,
  `share/applications/`, `share/icons/` and `share/doc/rust-browser/`.
- **AppDir**: `AppRun`, `.desktop`, `.DirIcon`, `usr/bin/rust-browser`
  wrapper, `usr/lib/rust-browser/{rust_browser,lib,data,bin}`, desktop entry,
  icon and docs under `usr/share/`. If `appimagetool` is on `PATH`, an
  `.AppImage` is also attempted (set `ARCH=x86_64`/`aarch64` accordingly); if
  `appimagetool` is absent (or fails), the ready-to-package `AppDir` is kept.
- **Debian `.deb`**: built with `dpkg-deb --build` when available; otherwise
  the full metadata/payload tree is kept as
  `rust-browser_<ver>_<deb-arch>.deb-tree/` with `DEBIAN/control`, `md5sums`,
  `/usr/bin/rust-browser`, `/usr/lib/rust-browser/...` and desktop/icon/docs
  files. Dependency line is `libgtk-3-0, ffmpeg`.
- **Checksums**: `SHA256SUMS-linux-<arch>` for file artifacts (`tar.gz`,
  optional AppImage/deb) when `sha256sum` exists.

Note: on Termux/PRoot-like hosts the system `ffmpeg`/`ffprobe` may be
dynamically linked against non-standard library prefixes. The packager copies
whatever is found on `PATH`; for redistributable Linux bundles, package on a
normal glibc build host or provide static/correctly-linked binaries. Use
`BUNDLE_FFMPEG=0` to rely on the distribution's `ffmpeg` dependency instead.

## Windows

Prerequisites: Flutter Windows release build at
`app/build/windows/x64/runner/Release/rust_browser.exe` (includes Flutter DLLs
and `data/flutter_assets`) and `webengine.dll` either already in that folder or
at `engine/target/release/webengine.dll`.

```powershell
# from the repository root (PowerShell 5.1+ or pwsh 7+)
pwsh -NoProfile -File scripts\package_windows.ps1 -DryRun
pwsh -NoProfile -File scripts\package_windows.ps1

# optional: point at a specific FFmpeg build directory
$env:FFMPEG_DIR = "C:\tools\ffmpeg\bin"
pwsh -NoProfile -File scripts\package_windows.ps1

# optional: package a custom bundle location
powershell -ExecutionPolicy Bypass -File scripts\package_windows.ps1 -Bundle C:\path\to\Release
```

The script:

1. Validates `rust_browser.exe` and `data\flutter_assets`, copies the release
   directory to a staging folder, refreshes `webengine.dll` from
   `engine\target\release\webengine.dll` when present (otherwise uses the
   bundle copy), and copies `ffmpeg.exe`/`ffprobe.exe` beside the executable
   from `FFMPEG_DIR` (checks `FFMPEG_DIR\ffmpeg.exe` and
   `FFMPEG_DIR\bin\ffmpeg.exe`) or `PATH`. Missing FFmpeg prints a warning with
   an actionable message; set `BUNDLE_FFMPEG=0` to skip copying.
2. Adds `FFMPEG_NOTICE.txt` and creates
   `dist\rust-browser-<ver>-windows-x64.zip` via `Compress-Archive`, then
   writes `dist\SHA256SUMS-windows-x64`.
3. Generates `dist\msix\AppxManifest.xml`, `dist\msix\package\` (payload +
   `Assets\*.png` from `packaging/windows/assets/`) and `README.txt`. If
   `makeappx.exe` is on `PATH`, it tries to pack an unsigned `.msix` in
   `dist\msix\`; otherwise it prints/keeps instructions for packing and signing
   with `makeappx.exe`/`signtool.exe`.
4. Generates the WiX v4 template `dist\wix\rust-browser.wxs`, a payload copy in
   `dist\wix\payload\`, and `README.txt` with `wix heat`/`wix build` commands.

MSIX signing requires a certificate whose publisher matches
`CN=Rust Browser Maintainers` in the manifest template (or edit the template).
The generated MSIX is unsigned and is not directly installable without signing.

## Android

Prerequisites: Android SDK/NDK, Java 17, Flutter, and the Rust engine staged
into `app/android/app/src/main/jniLibs/arm64-v8a/libwebengine.so` (normally via
`scripts/build_android.sh`, which is unchanged).

```bash
# inspect/check FFmpeg + print planned commands (also works without SDK/Gradle)
scripts/package_android.sh --dry-run

# build release APK + copy to dist/
scripts/package_android.sh
scripts/package_android.sh --apk

# build release AAB (Flutter `build appbundle` invokes Gradle bundleRelease)
scripts/package_android.sh --aab

# build both
scripts/package_android.sh --apk --aab

# package an already-built APK/AAB without invoking Flutter/Gradle
scripts/package_android.sh --skip-build

# verify/bundle FFmpeg arm64-v8a artifacts
FFMPEG_ANDROID_DIR=/path/to/ffmpeg/android/arm64-v8a scripts/package_android.sh --dry-run
```

Behavior:

- Default builds `flutter build apk --release --no-pub`, falling back to
  `./gradlew assembleRelease` when Flutter is not available.
- `--aab` builds `flutter build appbundle --release --no-pub` (Gradle task
  `bundleRelease`), falling back to `./gradlew bundleRelease`.
- Artifacts are copied from `app/build/app/outputs/...` to
  `dist/rust-browser-<ver>-android-arm64-v8a.apk`/`.aab` and listed in
  `dist/SHA256SUMS-android-arm64-v8a`.
- No device/emulator is required.
- FFmpeg check: looks in `FFMPEG_ANDROID_DIR` for arm64-v8a `ffmpeg`/`ffprobe`
  and/or `libffmpeg.so`, `libavcodec.so`, `libavformat.so`, `libavutil.so`, and
  also checks `app/android/app/src/main/jniLibs/arm64-v8a/`. If absent it emits
  an actionable warning (does not fail packaging): the host `ffmpeg` binary is
  not usable on Android, so an Android arm64-v8a build must be supplied and
  wired into the app's runtime packaging separately.
- `--dry-run` prints the FFmpeg check and build/copy commands and exits 0 even
  when Flutter/SDK/Gradle are missing.

## CI workflow

`.github/workflows/build.yml` keeps the existing Rust tests, Flutter
analyze/tests, conformance, WPT and screenshot regression steps, and adds
packaging/upload:

- **linux**: runs `scripts/package_linux.sh` and uploads the portable tar.gz,
  AppDir (and deb/AppImage/checksums if generated) as `rust-browser-linux`.
- **windows**: runs `scripts/package_windows.ps1` and uploads the zip,
  checksums, MSIX/WiX configs as `rust-browser-windows`.
- **android**: builds the APK as before, runs
  `scripts/package_android.sh --skip-build` and uploads APK/checksums as
  `rust-browser-android`. AAB is built when manually dispatched with
  `build_aab=true` or when repository variable `BUILD_ANDROID_AAB=true` is set;
  the AAB is included in the same artifact.

## FFmpeg bundling and licensing

The engine spawns `ffmpeg` as a subprocess (and `ffprobe` for probing), so
bundled binaries must be executable on the target platform and discoverable:

- Linux portable launcher prepends `<bundle>/bin` to `PATH`; AppDir and `.deb`
  wrappers prepend `<prefix>/lib/rust-browser/bin` (AppDir also has
  `usr/bin/rust-browser`).
- Windows puts `ffmpeg.exe`/`ffprobe.exe` next to `rust_browser.exe`; Windows
  `CreateProcess` searches the executable directory.
- Android does not use the host binary; `FFMPEG_ANDROID_DIR` is a verification
  hook and the Android FFmpeg integration remains a separate task.

FFmpeg is **not** vendored in this repository. Its license depends on how the
copied build was compiled:

- LGPL-2.1-or-later builds are redistributable with license notices and
  applicable source/relinkable-object obligations.
- GPL builds (for example with x264/x265) impose GPL obligations on the
  distributed combined work.
- Codec/patent rules vary by jurisdiction.

Both `packaging/linux/FFMPEG_NOTICE.txt` and
`packaging/windows/FFMPEG_NOTICE.txt` are **placeholders**. Replace them (or
add the actual license/source-offer files) before public redistribution and
record `ffmpeg -version` / its `configuration:` line for the shipped build.
When not bundling FFmpeg, ensure the platform dependency/install instructions
cover it (the `.deb` already depends on `ffmpeg`; Windows users need
`ffmpeg.exe`/`ffprobe.exe` on `PATH` or beside the app; Android needs an
Android build).

## Limitations

- `package_linux.sh` was tested on the existing arm64 Linux bundle in this
  workspace; AppImage creation only runs when `appimagetool` exists (not
  installed here), and `.deb` creation requires `dpkg-deb`.
- `package_windows.ps1` could not be executed in this Linux environment
  (PowerShell is not installed); it was validated by inspection only. Run
  `-DryRun` on Windows before release builds.
- `package_android.sh` was validated with `--dry-run`; no Gradle/Flutter Android
  build was run here. Actual APK/AAB output requires Android SDK/NDK and signing
  configuration (the prototype currently signs release with debug keys).
- The AppDir/portable/deb bundles copy Flutter's Linux bundle layout as
  produced by `flutter build linux`; they do not bundle host GTK/GL
  dependencies (the `.deb` declares `libgtk-3-0`; portable/AppImage users rely
  on their system GTK/GL stack).
- MSIX/WiX templates are starting configurations: MSIX needs signing and
  publisher alignment; WiX needs file harvesting via `wix heat` before build.

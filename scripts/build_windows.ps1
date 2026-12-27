# Build the Rust engine for Windows and place webengine.dll beside the app exe.
# Run from a normal PowerShell prompt on Windows with Rust + Flutter installed.
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot

cargo build --release --manifest-path "$Root\engine\Cargo.toml"

$dll = "$Root\engine\target\release\webengine.dll"
if (!(Test-Path $dll)) { throw "webengine.dll was not produced" }

# Flutter Windows release bundle (after `flutter build windows --release`).
$bundle = "$Root\app\build\windows\x64\runner\Release"
if (Test-Path $bundle) {
    Copy-Item $dll "$bundle\webengine.dll" -Force
    Write-Host "Copied webengine.dll -> $bundle"
}

Write-Host "Engine built: $dll"
Write-Host "Build app: cd app; flutter pub get; flutter build windows --release"
Write-Host "FFmpeg is required at runtime: install ffmpeg/ffprobe and put them in PATH (or set FFMPEG_BIN)."

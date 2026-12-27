#Requires -Version 5.1
<#
.SYNOPSIS
Package a built Flutter Windows release bundle into dist/ (zip + checksums +
MSIX/WiX templates, and optional MSIX when makeappx.exe is available).

.DESCRIPTION
Validates app\build\windows\x64\runner\Release\rust_browser.exe, stages
webengine.dll, copies the Flutter DLLs/data, optionally bundles ffmpeg.exe and
ffprobe.exe from FFMPEG_DIR or PATH, creates a zip with Compress-Archive,
writes SHA256 checksums, and generates MSIX/WiX configuration under dist\msix
and dist\wix. If makeappx.exe is on PATH it also tries to pack an unsigned MSIX
from dist\msix\package.

.PARAMETER Bundle
Path to the Flutter Windows Release folder. Defaults to
app\build\windows\x64\runner\Release.

.PARAMETER DryRun
Print detected paths and planned outputs without writing anything.

.PARAMETER Help
Show usage.

.EXAMPLE
pwsh -NoProfile -File scripts\package_windows.ps1
pwsh -NoProfile -File scripts\package_windows.ps1 -DryRun
powershell -ExecutionPolicy Bypass -File scripts\package_windows.ps1 -Bundle C:\path\to\Release
#>
[CmdletBinding()]
param(
  [string]$Bundle = "",
  [switch]$DryRun,
  [switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Show-Usage {
  Write-Host @"
Usage: scripts\package_windows.ps1 [-Bundle <ReleaseDir>] [-DryRun] [-Help]

Options:
  -Bundle DIR   Flutter Windows release bundle directory
                (default: app\build\windows\x64\runner\Release)
  -DryRun       Print detected paths/commands without writing artifacts
  -Help         Show this help

Environment:
  FFMPEG_DIR      Directory containing ffmpeg.exe/ffprobe.exe (or bin\)
  BUNDLE_FFMPEG=0 Skip bundling ffmpeg.exe/ffprobe.exe even if found

Outputs under dist\:
  rust-browser-<version>-windows-x64.zip
  SHA256SUMS-windows-x64
  msix\AppxManifest.xml, msix\package\, msix\README.txt (+ .msix if makeappx.exe)
  wix\rust-browser.wxs, wix\README.txt
"@
}

if ($Help) {
  Show-Usage
  exit 0
}

function Get-CommandPath {
  param([Parameter(Mandatory = $true)][string]$Name)
  $command = Get-Command $Name -ErrorAction SilentlyContinue
  if ($null -eq $command) { return $null }
  foreach ($propName in @("Path", "Source")) {
    $prop = $command.PSObject.Properties[$propName]
    if ($null -ne $prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne "") {
      return [string]$prop.Value
    }
  }
  return $null
}

function Find-FFmpegTool {
  param([Parameter(Mandatory = $true)][string]$ToolName)
  $exeName = $ToolName + ".exe"
  if ($env:FFMPEG_DIR) {
    $candidates = @(
      (Join-Path $env:FFMPEG_DIR $exeName),
      (Join-Path (Join-Path $env:FFMPEG_DIR "bin") $exeName)
    )
    foreach ($candidate in $candidates) {
      if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-Path -LiteralPath $candidate).Path
      }
    }
  }
  return (Get-CommandPath -Name $exeName)
}

function Expand-Template {
  param(
    [Parameter(Mandatory = $true)][string]$TemplatePath,
    [Parameter(Mandatory = $true)][hashtable]$Tokens
  )
  if (!(Test-Path -LiteralPath $TemplatePath -PathType Leaf)) {
    throw "Template not found: $TemplatePath"
  }
  $content = [System.IO.File]::ReadAllText($TemplatePath)
  foreach ($key in $Tokens.Keys) {
    $content = $content.Replace($key, [string]$Tokens[$key])
  }
  return $content
}

function Write-Utf8NoBom {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Content
  )
  $parent = Split-Path -Parent $Path
  if ($parent -and !(Test-Path -LiteralPath $parent)) {
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
  }
  $encoding = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($Path, $Content, $encoding)
}

$Root = Split-Path -Parent $PSScriptRoot
$Dist = Join-Path $Root "dist"
$Packaging = Join-Path $Root "packaging\windows"

# ---------------------------------------------------------------------------
# Version from app\pubspec.yaml
# ---------------------------------------------------------------------------
$pubspec = Join-Path $Root "app\pubspec.yaml"
if (!(Test-Path -LiteralPath $pubspec -PathType Leaf)) {
  throw "pubspec.yaml not found: $pubspec"
}
$versionMatch = Select-String -Path $pubspec -Pattern '^version:\s*([^\s#]+)' | Select-Object -First 1
if ($null -eq $versionMatch) {
  throw "Could not read version from $pubspec"
}
$fullVersion = $versionMatch.Matches[0].Groups[1].Value.Trim([char[]]@([char]34, [char]39))
if ([string]::IsNullOrWhiteSpace($fullVersion)) {
  throw "Could not read version from $pubspec"
}
$version = ($fullVersion -split '\+')[0]
$versionParts = @($version -split '\.')
while ($versionParts.Count -lt 4) {
  $versionParts += "0"
}
$version4 = ($versionParts[0..3] -join '.')
$arch = "x64"

# ---------------------------------------------------------------------------
# Validate bundle
# ---------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($Bundle)) {
  $Bundle = Join-Path $Root "app\build\windows\x64\runner\Release"
}
if (!(Test-Path -LiteralPath $Bundle -PathType Container)) {
  throw "Windows release bundle not found: $Bundle. Build it first with: cd app; flutter build windows --release"
}
$bundlePath = (Resolve-Path -LiteralPath $Bundle).Path
$exePath = Join-Path $bundlePath "rust_browser.exe"
if (!(Test-Path -LiteralPath $exePath -PathType Leaf)) {
  throw "rust_browser.exe not found in bundle: $bundlePath. Run: cd app; flutter build windows --release"
}
if (!(Test-Path -LiteralPath (Join-Path $bundlePath "data\flutter_assets") -PathType Container)) {
  throw "Incomplete Flutter Windows bundle (missing data\flutter_assets): $bundlePath"
}

$templateManifest = Join-Path $Packaging "AppxManifest.xml.in"
$templateWix = Join-Path $Packaging "installer.wxs.in"
$noticeTemplate = Join-Path $Packaging "FFMPEG_NOTICE.txt"
$assetsSource = Join-Path $Packaging "assets"
foreach ($required in @($templateManifest, $templateWix, $noticeTemplate)) {
  if (!(Test-Path -LiteralPath $required -PathType Leaf)) {
    throw "Packaging template missing: $required"
  }
}
if (!(Test-Path -LiteralPath $assetsSource -PathType Container)) {
  throw "Packaging assets directory missing: $assetsSource"
}

$packageName = "rust-browser-$version-windows-$arch"
$zipName = "$packageName.zip"
$msixName = "$packageName.msix"
$sumsName = "SHA256SUMS-windows-$arch"
$zipPath = Join-Path $Dist $zipName
$sumsPath = Join-Path $Dist $sumsName
$msixDir = Join-Path $Dist "msix"
$wixDir = Join-Path $Dist "wix"

$engineDll = Join-Path $Root "engine\target\release\webengine.dll"
$bundleEngineDll = Join-Path $bundlePath "webengine.dll"
if (!(Test-Path -LiteralPath $engineDll -PathType Leaf) -and !(Test-Path -LiteralPath $bundleEngineDll -PathType Leaf)) {
  throw "webengine.dll not found in bundle or engine\target\release. Build the engine first: cargo build --release --manifest-path engine\Cargo.toml"
}

$ffmpegTools = @{}
foreach ($tool in @("ffmpeg", "ffprobe")) {
  $ffmpegTools[$tool] = Find-FFmpegTool -ToolName $tool
}
$makeappxPath = Get-CommandPath -Name "makeappx.exe"

# ---------------------------------------------------------------------------
# Dry run
# ---------------------------------------------------------------------------
if ($DryRun) {
  Write-Host "Dry run: no artifacts will be written."
  Write-Host "Repository:    $Root"
  Write-Host "Bundle:        $bundlePath"
  Write-Host "Version:       $version (pubspec: $fullVersion, MSIX/WiX: $version4)"
  Write-Host "Arch:          $arch"
  Write-Host "Dist:          $Dist"
  if (Test-Path -LiteralPath $engineDll -PathType Leaf) {
    Write-Host "webengine.dll: would copy from $engineDll"
  } else {
    Write-Host "webengine.dll: would use existing $bundleEngineDll"
  }
  if ($env:BUNDLE_FFMPEG -eq "0") {
    Write-Host "FFmpeg:        skipped (BUNDLE_FFMPEG=0)"
  } else {
    foreach ($tool in @("ffmpeg", "ffprobe")) {
      $found = $ffmpegTools[$tool]
      if ($found) {
        Write-Host "FFmpeg ${tool}:  $found"
      } else {
        Write-Host "FFmpeg ${tool}:  NOT FOUND (would warn; set FFMPEG_DIR or install on PATH)"
      }
    }
  }
  Write-Host "Plan:"
  Write-Host "  stage bundle -> $packageName\ (copy DLLs/data + webengine.dll + optional ffmpeg)"
  Write-Host "  Compress-Archive -> $zipPath"
  Write-Host "  checksums -> $sumsPath"
  Write-Host "  MSIX manifest -> $msixDir\AppxManifest.xml (+ package\ and README.txt)"
  if ($makeappxPath) {
    Write-Host "  makeappx.exe found at $makeappxPath; would try packing $msixDir\$msixName"
  } else {
    Write-Host "  makeappx.exe not found; would keep manifest + package + instructions only"
  }
  Write-Host "  WiX template -> $wixDir\rust-browser.wxs (+ README.txt)"
  exit 0
}

# ---------------------------------------------------------------------------
# Stage in a temporary directory, then publish to dist
# ---------------------------------------------------------------------------
New-Item -ItemType Directory -Path $Dist -Force | Out-Null
$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("rust-browser-windows-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
$builtArtifacts = New-Object System.Collections.Generic.List[string]

try {
  $stage = Join-Path $tmpRoot $packageName
  New-Item -ItemType Directory -Path $stage -Force | Out-Null
  Copy-Item -Path (Join-Path $bundlePath "*") -Destination $stage -Recurse -Force

  # Ensure data\flutter_assets and DLLs were copied.
  if (!(Test-Path -LiteralPath (Join-Path $stage "data\flutter_assets") -PathType Container)) {
    throw "Staged bundle is missing data\flutter_assets after copy"
  }

  # Latest engine DLL from engine\target\release when present, otherwise use bundle copy.
  $stagedDll = Join-Path $stage "webengine.dll"
  if (Test-Path -LiteralPath $engineDll -PathType Leaf) {
    Copy-Item -LiteralPath $engineDll -Destination $stagedDll -Force
    Write-Host "Copied webengine.dll <- $engineDll"
  } elseif (!(Test-Path -LiteralPath $stagedDll -PathType Leaf)) {
    throw "webengine.dll missing from staged bundle"
  } else {
    Write-Host "Using webengine.dll from bundle"
  }

  # Optional FFmpeg beside the exe (CreateProcess finds it in the exe directory).
  if ($env:BUNDLE_FFMPEG -eq "0") {
    Write-Host "FFmpeg bundling skipped (BUNDLE_FFMPEG=0)"
  } else {
    foreach ($tool in @("ffmpeg", "ffprobe")) {
      $source = $ffmpegTools[$tool]
      if ($source) {
        Copy-Item -LiteralPath $source -Destination (Join-Path $stage ($tool + ".exe")) -Force
        Write-Host "Bundled $tool.exe <- $source"
      } else {
        Write-Warning "$tool.exe not found in FFMPEG_DIR or PATH; this bundle will rely on a system FFmpeg installation."
      }
    }
  }
  Copy-Item -LiteralPath $noticeTemplate -Destination (Join-Path $stage "FFMPEG_NOTICE.txt") -Force

  # Zip archive.
  if (Test-Path -LiteralPath $zipPath) {
    Remove-Item -LiteralPath $zipPath -Force
  }
  Compress-Archive -Path $stage -DestinationPath $zipPath -CompressionLevel Optimal
  if (!(Test-Path -LiteralPath $zipPath -PathType Leaf)) {
    throw "Compress-Archive did not produce $zipPath"
  }
  $builtArtifacts.Add($zipName)
  Write-Host "Zip archive: $zipPath"

  # MSIX configuration + payload staging.
  if (Test-Path -LiteralPath $msixDir) {
    Remove-Item -LiteralPath $msixDir -Recurse -Force
  }
  $msixPackageDir = Join-Path $msixDir "package"
  $msixAssetsDir = Join-Path $msixPackageDir "Assets"
  New-Item -ItemType Directory -Path $msixAssetsDir -Force | Out-Null
  Copy-Item -Path (Join-Path $stage "*") -Destination $msixPackageDir -Recurse -Force
  Copy-Item -Path (Join-Path $assetsSource "*.png") -Destination $msixAssetsDir -Force

  $tokens = @{
    "@VERSION4@" = $version4
    "@VERSION@" = $version
    "@ARCH@" = $arch
  }
  $manifestContent = Expand-Template -TemplatePath $templateManifest -Tokens $tokens
  Write-Utf8NoBom -Path (Join-Path $msixDir "AppxManifest.xml") -Content $manifestContent
  Write-Utf8NoBom -Path (Join-Path $msixPackageDir "AppxManifest.xml") -Content $manifestContent

  $msixBuilt = $false
  if ($makeappxPath) {
    $msixPath = Join-Path $msixDir $msixName
    Write-Host "makeappx.exe found; packing unsigned MSIX: $msixPath"
    try {
      & $makeappxPath pack /d $msixPackageDir /p $msixPath /o
      if ($LASTEXITCODE -ne 0) {
        throw "makeappx.exe exited with code $LASTEXITCODE"
      }
      if (Test-Path -LiteralPath $msixPath -PathType Leaf) {
        $msixBuilt = $true
        $builtArtifacts.Add("msix/$msixName")
        Write-Host "MSIX package: $msixPath (unsigned; sign with signtool before install)"
      }
    } catch {
      Write-Warning "makeappx.exe packaging failed: $($_.Exception.Message). Manifest and package folder were kept for manual packing."
    }
  } else {
    Write-Host "makeappx.exe not found; keeping MSIX manifest, package folder and instructions (no .msix built)."
  }

  $makeappxNote = if ($makeappxPath) { "Detected makeappx.exe at: $makeappxPath" } else { "makeappx.exe was NOT found on PATH; no .msix was built." }
  $msixReadme = @'
MSIX packaging instructions
===========================

{0}

The manifest and payload are ready under:
  {1}\AppxManifest.xml
  {1}\package\

To build an unsigned MSIX on Windows with the Windows SDK:
  makeappx.exe pack /d "{1}\package" /p "{1}\rust-browser-{2}-windows-x64.msix" /o

To sign the MSIX (self-signed cert for testing or a trusted cert for release):
  signtool.exe sign /fd SHA256 /a "{1}\rust-browser-{2}-windows-x64.msix"

Notes:
- The manifest uses Publisher "CN=Rust Browser Maintainers"; the signing
  certificate subject must match that publisher exactly.
- The payload includes ffmpeg.exe/ffprobe.exe only if they were found during
  packaging. Review FFMPEG_NOTICE.txt before distribution.
- Install with: Add-AppxPackage .\rust-browser-{2}-windows-x64.msix
'@
  $msixReadme = $msixReadme -f $makeappxNote, $msixDir, $version
  Write-Utf8NoBom -Path (Join-Path $msixDir "README.txt") -Content $msixReadme

  # WiX template + payload + instructions.
  if (Test-Path -LiteralPath $wixDir) {
    Remove-Item -LiteralPath $wixDir -Recurse -Force
  }
  $wixPayloadDir = Join-Path $wixDir "payload"
  New-Item -ItemType Directory -Path $wixPayloadDir -Force | Out-Null
  Copy-Item -Path (Join-Path $stage "*") -Destination $wixPayloadDir -Recurse -Force
  $wixContent = Expand-Template -TemplatePath $templateWix -Tokens $tokens
  Write-Utf8NoBom -Path (Join-Path $wixDir "rust-browser.wxs") -Content $wixContent

  $wixReadme = @'
WiX MSI template instructions
==============================

The WiX v4 template is at:
  {0}\rust-browser.wxs
The payload to install is in:
  {0}\payload\

The template expects a ComponentGroup named PayloadComponents harvested from
the payload (run from the repository root on Windows with WiX v4 installed):

  wix heat dir "{0}\payload" -cg PayloadComponents -dr INSTALLFOLDER -sreg -scom -sfrag -var var.PayloadPath -out "{0}\PayloadComponents.wxs"
  wix build "{0}\rust-browser.wxs" "{0}\PayloadComponents.wxs" -d PayloadPath="{0}\payload" -o "{0}\rust-browser-{1}-windows-x64.msi"

Review FFMPEG_NOTICE.txt and license obligations before distributing the MSI.
'@
  $wixReadme = $wixReadme -f $wixDir, $version
  Write-Utf8NoBom -Path (Join-Path $wixDir "README.txt") -Content $wixReadme

  # Checksums for file artifacts published in dist.
  $sumLines = New-Object System.Collections.Generic.List[string]
  foreach ($rel in $builtArtifacts) {
    $full = Join-Path $Dist ($rel -replace '/', '\')
    if (Test-Path -LiteralPath $full -PathType Leaf) {
      $hash = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLowerInvariant()
      $sumLines.Add("$hash  $($rel -replace '\\', '/')")
    }
  }
  Write-Utf8NoBom -Path $sumsPath -Content (($sumLines -join "`n") + "`n")
  Write-Host "Checksums: $sumsPath"

  Write-Host "Done. Windows artifacts are in $Dist"
} finally {
  if (Test-Path -LiteralPath $tmpRoot) {
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}

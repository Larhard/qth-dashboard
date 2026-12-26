#!/usr/bin/env pwsh
# Cuts a release: bumps the version, builds a release APK, and writes a
# version-stamped copy to dist/.
#
# Usage:  .\scripts\release.ps1 [major|minor|patch|build]   (default: build)
#
# Output: dist\qth_dashboard-vX.Y.Z+B.apk
param(
    [ValidateSet('major', 'minor', 'patch', 'build')]
    [string]$Part = 'build'
)
$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..'

# 1. Bump the single source of truth.
& (Join-Path $PSScriptRoot 'bump.ps1') $Part

# 2. Read back the new version.
$content = [IO.File]::ReadAllText((Join-Path $root 'pubspec.yaml'))
$content -match '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)' | Out-Null
$ver = $Matches[1]; $bld = $Matches[2]

# 3. Build the release APK.
# Native tools (dart, flutter) print progress on stderr; with 'Stop' Windows
# PowerShell 5.1 turns that into a terminating error when output is redirected.
# From here on only exit codes ($LASTEXITCODE) decide success.
$ErrorActionPreference = 'Continue'
Push-Location $root
try {
    # Refresh the bundled ham-radio reference lists (best effort: on failure the
    # previous files are kept and the build continues). Lists fetched less than
    # 7 days ago are kept; $env:FORCE_REFS=1 fetches every list, $env:SKIP_REFS=1
    # none.
    if ($env:SKIP_REFS -ne '1') {
        $age = @(if ($env:FORCE_REFS -ne '1') { '--max-age-days'; '7' })
        dart run tool/fetch_refs.dart @age
        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Some reference lists failed to update - previous data kept.'
        }
    }
    # Bundled worldwide playground table (assets/refs/playground.tsv): refresh
    # countries older than 80 days, rebuild from the per-country cache. Best
    # effort: on failure the previous file is kept. $env:SKIP_PLAYGROUNDS=1
    # skips it; $env:PLAYGROUNDS_CACHE_ONLY=1 rebuilds from the cache offline.
    if ($env:SKIP_PLAYGROUNDS -ne '1') {
        # @(...) keeps a one-item list an array (else PowerShell unrolls it to a
        # string and splatting passes it character by character).
        $pg = @(if ($env:PLAYGROUNDS_CACHE_ONLY -eq '1') { '--cache-only' } else { '--max-age-days'; '80' })
        dart run tool/fetch_playgrounds.dart --pack world @pg
        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Playground data not refreshed - previous file kept.'
        }
    }

    # One sideloadable APK for real phones (ARM only): x86_64 is emulator-only
    # and added ~23 MB. Debug builds and `flutter run` still cover emulators.
    # Optional default catalogue URL baked into the build (e.g. your VPS): $env:QTH_CATALOG_URL
    $def = @(); if ($env:QTH_CATALOG_URL) { $def = @("--dart-define=QTH_CATALOG_URL=$env:QTH_CATALOG_URL") }
    flutter build apk --release --target-platform android-arm,android-arm64 @def
    if ($LASTEXITCODE -ne 0) { throw "flutter build failed" }

    $dist = Join-Path $root 'dist'
    if (-not (Test-Path $dist)) { New-Item -ItemType Directory $dist | Out-Null }
    $out = Join-Path $dist "qth_dashboard-v$ver+$bld.apk"
    Copy-Item 'build\app\outputs\flutter-apk\app-release.apk' $out -Force -ErrorAction Stop
    Write-Host "`nRelease ready: $out"
    # The deploy bundle for https://<server>/android/ (APK + download page +
    # latest.json; upload: deploy\upload.ps1 -Android). Packing only: a failure
    # here never fails the release.
    try {
        & (Join-Path $root 'deploy\build_android.ps1') -Apk $out
        if ($LASTEXITCODE -ne 0) { Write-Warning 'Android deploy bundle not made (see above); the APK is fine.' }
    } catch {
        Write-Warning "Android deploy bundle not made: $_"
    }
}
finally { Pop-Location }

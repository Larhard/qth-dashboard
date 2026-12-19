#!/usr/bin/env pwsh
# Prepares a rendered region for publishing: splits files > 1.9 GiB into parts,
# computes SHA-256 per part and for the whole file, copies everything to
# dist\offline-maps\release\ and adds/updates the region in catalog.json there
# (via tool/build_map_catalog.dart). Docker only; uses a local `dart` if present.
#
# Usage:
#   .\scripts\offline_maps\package_region.ps1 pl-mountains        # dist\offline-maps\pl-mountains.mbtiles
#   .\scripts\offline_maps\package_region.ps1 dist\offline-maps\my-area.mbtiles `
#         [--base-url https://github.com/Larhard/qth-dashboard/releases/download/offline-maps] `
#         [--part-size BYTES]
# Then upload dist\offline-maps\release\* — see docs\offline-maps.md ("Publish").
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_docker.ps1')
$DartImage = 'dart:3.14.4-sdk'

if ($args.Count -lt 1 -or $args[0] -in @('-h', '--help')) {
    Get-Content $PSCommandPath | Select-Object -Skip 1 -First 12
    exit 1
}
$src = ("$($args[0])" -replace '\\', '/') -replace '^\./', ''
if (-not $src.EndsWith('.mbtiles')) { $src = "dist/offline-maps/$src.mbtiles" }
if (-not (Test-Path (Join-Path $Script:RepoDir $src))) { throw "not found: $src (paths are relative to the repo root)" }

$baseUrl = @()
$pyArgs = @()
$i = 1
while ($i -lt $args.Count) {
    switch ("$($args[$i])") {
        '--base-url'  { $baseUrl = @('--base-url', "$($args[$i + 1])"); $i += 2 }
        '--part-size' { $pyArgs = @('--part-size', "$($args[$i + 1])"); $i += 2 }
        default { throw "unknown option $($args[$i])" }
    }
}
$out = 'dist/offline-maps/release'
$id = [IO.Path]::GetFileNameWithoutExtension($src)

Initialize-MapImage
Invoke-MapContainer python3 /repo/scripts/offline_maps/render/package_region.py "/repo/$src" --out-dir "/repo/$out" @pyArgs

$catArgs = @('--package', "$out/$id.package.json", '--catalog', "$out/catalog.json",
             '--regions', 'scripts/offline_maps/regions.json') + $baseUrl
Push-Location $Script:RepoDir
try {
    if (Get-Command dart -ErrorAction SilentlyContinue) {
        dart tool/build_map_catalog.dart @catArgs
    } else {
        docker run --rm -e HOME=/tmp -v "$($Script:RepoDir):/repo" -w /repo $DartImage dart tool/build_map_catalog.dart @catArgs
    }
    if ($LASTEXITCODE -ne 0) { throw 'catalogue update failed' }
} finally { Pop-Location }
Write-Host "Ready to upload: $out/ (catalog.json + $id.mbtiles[.partN])"

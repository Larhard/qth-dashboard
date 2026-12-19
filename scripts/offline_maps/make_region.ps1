#!/usr/bin/env pwsh
# Renders an offline-map region to a raster MBTiles file using Docker only
# (QGIS + GDAL + osmium inside the qth-offline-maps image). See docs\offline-maps.md.
#
# Usage:
#   .\scripts\offline_maps\make_region.ps1 pl-mountains               # region id from regions.json
#   .\scripts\offline_maps\make_region.ps1 19.90,49.20,20.04,49.29 --minzoom 10 --maxzoom 15 `
#         --extracts europe/poland/malopolskie,europe/slovakia --id my-area
#   .\scripts\offline_maps\make_region.ps1 pl-country --estimate       # tile count only
# Options (passed to render/make_region.py): --minzoom N --maxzoom N --format jpg|png
#   --out dist/offline-maps/x.mbtiles --threads N --refresh --sea --estimate
# Env: QTH_MAPS_CACHE (host cache dir; default: Docker volume qth-offline-maps-cache),
#      QTH_MAPS_REBUILD=1 (rebuild the image).
# Output defaults to dist\offline-maps\<id>.mbtiles. Re-running reuses cached downloads and steps.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_docker.ps1')

if ($args.Count -lt 1 -or $args[0] -in @('-h', '--help')) {
    Get-Content $PSCommandPath | Select-Object -Skip 1 -First 15
    exit 1
}
# PowerShell splits "19.9,49.2,..." into an array; join it back.
$target = if ($args[0] -is [array]) { ($args[0] | ForEach-Object { "$_" }) -join ',' } else { "$($args[0])" }
$sel = if ($target -match '^-?[0-9.]+,-?[0-9.]+,-?[0-9.]+,-?[0-9.]+$') { @('--bbox', $target) } else { @('--region', $target) }

$rest = @()
$i = 1
while ($i -lt $args.Count) {
    $a = "$($args[$i])"
    if ($a -eq '--out') {
        $rest += @('--out', '/repo/' + (("$($args[$i + 1])" -replace '\\', '/') -replace '^\./', ''))
        $i += 2
    } elseif ($args[$i] -is [array]) {
        $rest += (($args[$i] | ForEach-Object { "$_" }) -join ','); $i++
    } else { $rest += $a; $i++ }
}

Initialize-MapImage
$sw = [Diagnostics.Stopwatch]::StartNew()
Invoke-MapContainer python3 /repo/scripts/offline_maps/render/make_region.py @sel @rest
Write-Host ("Total wall time: {0:N0} s" -f $sw.Elapsed.TotalSeconds)

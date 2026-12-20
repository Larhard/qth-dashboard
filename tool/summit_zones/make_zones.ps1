#!/usr/bin/env pwsh
# Precomputes summit activation zones (SOTA/GMA/HEMA…) from Copernicus GLO-30 in
# the qth-offline-maps Docker image and writes assets/zones/. See docs/summit-zones.md.
#
# Usage:
#   .\tool\summit_zones\make_zones.ps1 --bbox 14.07,49.0,24.15,54.84   # Poland proof run
#   .\tool\summit_zones\make_zones.ps1                                 # world (hours; resumable)
#   .\tool\summit_zones\make_zones.ps1 --estimate                      # tiles + download size only
#   .\tool\summit_zones\make_zones.ps1 test                            # Python tests
# Options (make_zones.py): --programs sota,gma --workers N --downloads N --keep-dem
#   --cap-m 3000 --search-m 150 --tol-m 12 --scale 100000 --no-pack --allow-shrink
# Cache: Docker volume qth-offline-maps-cache, /cache/zones (results per DEM tile, own
# DEM downloads); DEM tiles already in /cache/dem (offline maps) are reused, never deleted.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\..\scripts\offline_maps\_docker.ps1')
Initialize-MapImage
$sw = [Diagnostics.Stopwatch]::StartNew()
if ($args.Count -ge 1 -and "$($args[0])" -eq 'test') {
    Invoke-MapContainer python3 -m pytest -q -p no:cacheprovider /repo/tool/summit_zones
} else {
    # PowerShell splits "14.07,49.0,..." into an array; join it back.
    $rest = @($args | ForEach-Object { if ($_ -is [array]) { ($_ | ForEach-Object { "$_" }) -join ',' } else { "$_" } })
    Invoke-MapContainer python3 /repo/tool/summit_zones/make_zones.py @rest
}
Write-Host ("Total wall time: {0:N0} s" -f $sw.Elapsed.TotalSeconds)

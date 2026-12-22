#!/usr/bin/env pwsh
# Builds the park and lake activation zones (tool/park_zones/build_park_zones.dart)
# in Docker: image qth-park-zones:1 = qth-offline-maps:1 (osmium, GDAL python3)
# + a Dart SDK. The repo is mounted at /repo, the work cache at /cache: by default
# the Docker volume qth-park-zones-cache (a Windows bind mount reads at ~25 MB/s,
# far too slow for the 85 GB planet); set QTH_PARK_ZONES_CACHE to a host
# directory to use that instead. Logs and small files go to .park_zones_cache/
# (gitignored), the output to dist/park-zones/. See docs/park-zones.md.
#
# Usage:
#   .\tool\park_zones\make_park_zones.ps1 --pbf /cache/poland-latest.osm.pbf --countries PL --out dist/park-zones-pl
#   .\tool\park_zones\make_park_zones.ps1 -Detach --connections 8 --log .park_zones_cache/world.log   # world, in the background
# Every builder option is passed through (see the header of build_park_zones.dart).
# World runs (no --pbf / --features): the planet is downloaded on the HOST first
# (host Dart, into .park_zones_cache/, kept) because container networking on
# Docker Desktop can be very slow (measured 0.3-3 MB/s vs 11+ MB/s per connection
# on the host); the container then reads it from the bind mount. -DownloadInContainer
# downloads inside the container instead (Linux hosts).
# -Detach: world runs relaunch this script hidden (output in
# .park_zones_cache/make_park_zones.out); other runs start the container in the
# background as `qth-park-zones` (`docker logs -f qth-park-zones`). Every stage is
# resumable: just run the same command again.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\..\scripts\offline_maps\_docker.ps1')
$ZonesImage = 'qth-park-zones:1'   # bump together with tool/park_zones/Dockerfile

$detach = $false
$inContainer = $false
$rest = @()
foreach ($a in $args) {
    if ("$a" -eq '-Detach') { $detach = $true; continue }
    if ("$a" -eq '-DownloadInContainer') { $inContainer = $true; continue }
    # PowerShell splits "PL,DE" into an array; join it back.
    if ($a -is [array]) { $rest += (($a | ForEach-Object { "$_" }) -join ',') } else { $rest += "$a" }
}

$world = -not (($rest -contains '--pbf') -or ($rest -contains '--features'))
$cache = Join-Path $Script:RepoDir '.park_zones_cache'
New-Item -ItemType Directory -Force $cache | Out-Null
if ($world -and -not $inContainer -and $detach) {
    $out = Join-Path $cache 'make_park_zones.out'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath) + $rest
    $p = Start-Process powershell -ArgumentList $argList -WindowStyle Hidden -RedirectStandardOutput $out `
        -RedirectStandardError "$out.err" -PassThru
    Write-Host "Started the world run in the background: PID $($p.Id), output $out"
    return
}

Initialize-MapImage
docker image inspect $ZonesImage *> $null
if ($env:QTH_MAPS_REBUILD -eq '1' -or $LASTEXITCODE -ne 0) {
    Write-Host "Building Docker image $ZonesImage ..."
    docker build -t $ZonesImage $PSScriptRoot
    if ($LASTEXITCODE -ne 0) { throw 'docker build failed' }
}
# Relative imports only: an empty package config keeps the Windows
# .dart_tool/package_config.json of the repo out of it.
[IO.File]::WriteAllText((Join-Path $cache 'package_config.json'), '{"configVersion":2,"packages":[]}')
if ($world -and -not $inContainer) {
    # Download on the host (resumable), then hand the planet to the container.
    $dl = @()
    for ($i = 0; $i -lt $rest.Count; $i++) {
        if (@('--connections', '--planet-url', '--log') -contains $rest[$i]) { $dl += $rest[$i], $rest[$i + 1]; $i++ }
    }
    Push-Location $Script:RepoDir
    try {
        $ErrorActionPreference = 'Continue'
        & dart "--packages=$(Join-Path $cache 'package_config.json')" tool/park_zones/build_park_zones.dart `
            --download-only --keep-pbf --work .park_zones_cache @dl
        if ($LASTEXITCODE -ne 0) { throw "planet download failed (exit $LASTEXITCODE)" }
        $ErrorActionPreference = 'Stop'
    } finally { Pop-Location }
    $planet = Get-ChildItem $cache -Filter 'planet-*.osm.pbf' | Where-Object { $_.Name -match '^planet-[0-9]+\.osm\.pbf$' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $planet) { throw 'no planet-*.osm.pbf in .park_zones_cache after the download' }
    $rest += '--pbf', "/repo/.park_zones_cache/$($planet.Name)"
    $detach = $false   # already in the background (or the caller waits)
}
$cmd = @('dart', '--packages=/repo/.park_zones_cache/package_config.json', '/repo/tool/park_zones/build_park_zones.dart',
    '--work', '/cache', '--python', 'python3') + $rest
$cacheMount = 'qth-park-zones-cache'
if ($env:QTH_PARK_ZONES_CACHE) {
    New-Item -ItemType Directory -Force $env:QTH_PARK_ZONES_CACHE | Out-Null
    $cacheMount = (Resolve-Path $env:QTH_PARK_ZONES_CACHE).Path
}
$mounts = @('-v', "$($Script:RepoDir):/repo", '-v', "$($cacheMount):/cache")
$userArgs = @()
if ($IsLinux) { $userArgs = @('--user', "$(id -u):$(id -g)") }
# Native stderr must not abort the script (PowerShell 5.1 wraps it as an error).
$ErrorActionPreference = 'Continue'
$sw = [Diagnostics.Stopwatch]::StartNew()
if ($detach) {
    docker rm -f qth-park-zones *> $null
    docker run -d --name qth-park-zones @userArgs -e HOME=/tmp @mounts -w /repo $ZonesImage @cmd
    if ($LASTEXITCODE -ne 0) { throw 'docker run failed' }
    Write-Host 'Started container qth-park-zones (docker logs -f qth-park-zones).'
} else {
    docker run --rm @userArgs -e HOME=/tmp @mounts -w /repo $ZonesImage @cmd
    if ($LASTEXITCODE -ne 0) { throw "container command failed (exit $LASTEXITCODE)" }
    Write-Host ("Total wall time: {0:N0} s" -f $sw.Elapsed.TotalSeconds)
}

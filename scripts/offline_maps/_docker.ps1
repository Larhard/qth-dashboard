# Shared helper for the offline-map scripts (PowerShell 5.1+, Windows or pwsh on
# Linux): builds the renderer image when needed and runs a command in it with
# the repo mounted at /repo and the download/work cache at /cache.
# Dot-sourced by make_region.ps1 / package_region.ps1.

$Script:Image   = 'qth-offline-maps:1'   # bump together with scripts/offline_maps/Dockerfile
$Script:MapsDir = $PSScriptRoot
$Script:RepoDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
# Downloads + work files live in a Docker volume by default (fast on every OS;
# SQLite on a Windows bind mount is ~50x slower). Set QTH_MAPS_CACHE to a host
# directory to keep them there instead (fine on Linux).
$Script:CacheMount = 'qth-offline-maps-cache'
if ($env:QTH_MAPS_CACHE) {
    if (-not (Test-Path $env:QTH_MAPS_CACHE)) { New-Item -ItemType Directory -Force $env:QTH_MAPS_CACHE | Out-Null }
    $Script:CacheMount = (Resolve-Path $env:QTH_MAPS_CACHE).Path
}

function Initialize-MapImage {
    docker image inspect $Script:Image *> $null
    if ($env:QTH_MAPS_REBUILD -eq '1' -or $LASTEXITCODE -ne 0) {
        Write-Host "Building Docker image $Script:Image (first run downloads ~2.6 GB) ..."
        docker build -t $Script:Image $Script:MapsDir
        if ($LASTEXITCODE -ne 0) { throw 'docker build failed' }
    }
}

function Invoke-MapContainer {
    param([Parameter(ValueFromRemainingArguments = $true)] [string[]] $Command)
    $userArgs = @()
    if ($IsLinux) { $userArgs = @('--user', "$(id -u):$(id -g)") }
    docker run --rm @userArgs -e HOME=/tmp `
        -v "$($Script:RepoDir):/repo" -v "$($Script:CacheMount):/cache" `
        -w /repo $Script:Image @Command
    if ($LASTEXITCODE -ne 0) { throw "container command failed (exit $LASTEXITCODE)" }
}

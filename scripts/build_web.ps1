# Builds the QTH Planner web app (PC browsers: Windows / Linux) into build\web.
#
# Usage:  .\scripts\build_web.ps1 [-BaseHref /path/]
#
# -BaseHref  needed only when the site is served from a sub-path,
#            e.g. https://example.org/qth/  ->  -BaseHref /qth/
#
# The output is a static site: copy build\web to any static host.
param(
    [string]$BaseHref = '/'
)
$ErrorActionPreference = 'Stop'

if (-not ($BaseHref.StartsWith('/') -and $BaseHref.EndsWith('/'))) {
    Write-Error '-BaseHref must start and end with /'
    exit 1
}

$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    flutter build web --release -t lib/main_planner.dart --base-href $BaseHref
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}

Write-Host ''
Write-Host "Built: $root\build\web"
Write-Host 'Serve it locally, then open http://localhost:8080/ :'
Write-Host '  python -m http.server -d build/web 8080'
Write-Host "It is a static site: copy build\web to any static web host (base href: $BaseHref)."
Write-Host 'Map tiles come from OpenStreetMap / OpenTopoMap (online, interactive use only).'
Write-Host 'Reference lists are the ones bundled at build time: rebuild to update them.'

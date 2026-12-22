# Builds the QTH Planner web app (PC browsers: Windows / Linux) into build\web.
#
# Usage:  .\scripts\build_web.ps1 [-BaseHref /path/] [-LocalCanvasKit]
#
# -BaseHref        needed only when the site is served from a sub-path,
#                  e.g. https://example.org/qth/  ->  -BaseHref /qth/
# -LocalCanvasKit  serve CanvasKit (the renderer's WebAssembly) from the site
#                  itself instead of Google's CDN (www.gstatic.com); used by
#                  deploy\deploy.ps1 and matches deploy/nginx/qth.conf's CSP.
#
# The output is a static site: copy build\web to any static host. It includes
# offline_manifest.json + qth_sw.js (tool/web_offline_manifest.dart) for the
# planner's "Make available offline..." (https only).
param(
    [string]$BaseHref = '/',
    [switch]$LocalCanvasKit
)
$ErrorActionPreference = 'Stop'

if (-not ($BaseHref.StartsWith('/') -and $BaseHref.EndsWith('/'))) {
    Write-Error '-BaseHref must start and end with /'
    exit 1
}

$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $cdnArgs = @()
    if ($LocalCanvasKit) { $cdnArgs = @('--no-web-resources-cdn') }
    flutter build web --release -t lib/main_planner.dart --base-href $BaseHref @cdnArgs
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    # Offline mode (docs/hosting.md §3.2): list the build's files and stamp the
    # service worker's version. Fails when the build is not usable offline.
    dart tool/web_offline_manifest.dart build/web
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}

Write-Host ''
Write-Host "Built: $root\build\web"
Write-Host 'Serve it locally, then open http://localhost:8080/ :'
Write-Host '  python -m http.server -d build/web 8080'
Write-Host "It is a static site: copy build\web to any static web host (base href: $BaseHref),"
Write-Host 'or deploy it to your own server with deploy\deploy.ps1 (docs/hosting.md).'
Write-Host 'Map tiles come from OpenStreetMap / OpenTopoMap (online, interactive use only).'
Write-Host 'Reference lists are the ones bundled at build time: rebuild to update them.'

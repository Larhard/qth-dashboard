# Deploys the QTH Planner (web) and/or offline map / POI packs to your own
# server over ssh, in one go: deploy\build.ps1 (no ssh), then
# deploy\upload.ps1 (all ssh at the end). Run the two yourself to build now
# and upload later, e.g. when your ssh key asks for a passphrase and you don't
# want to wait for the build (docs/hosting.md section 3). Server setup and
# nginx config: docs/hosting.md, deploy/nginx/qth.conf.
#
# Usage:
#   .\deploy\deploy.ps1 -HostName USER@HOST [-Web] [-Maps] [options]
#
#   -HostName USER@HOST  ssh destination (or env QTH_DEPLOY_HOST). Use an ssh
#                        key (ssh-agent / ~\.ssh\config); this script stores
#                        no credentials.
#   -Port N              ssh port (or env QTH_DEPLOY_PORT; default 22)
#   -Identity FILE       ssh private key file (or env QTH_DEPLOY_IDENTITY)
#   -SshOption OPT,...   extra `ssh -o OPT`, e.g. StrictHostKeyChecking=accept-new
#   -Root DIR            remote root (or env QTH_DEPLOY_ROOT; default /home/qth)
#   -Web                 build the planner and switch <root>/web to it atomically
#   -SkipBuild           with -Web: deploy the existing build\web as it is
#   -BaseHref PATH       with -Web: base href (default /)
#   -Keep N              with -Web: web releases kept on the server (default 2)
#   -Maps                upload packs from -MapsDir (default dist\offline-maps\release):
#                        every file except catalog.json and *.package.json goes
#                        to <root>/maps/<subdir>/ (files of the same size already
#                        there are skipped); catalog.json goes LAST, atomically,
#                        to <root>/maps/catalog.json.
#   -Subdir PATH         with -Maps: remote sub-directory for the pack files,
#                        e.g. v/2026-12-20 (match package_region --base-url)
#   -Verify              with -Maps: also check the SHA-256 of the files that
#                        were skipped (uploaded files are always checked)
#   -CatalogOnly         with -Maps: upload only catalog.json (map files live on
#                        GitHub Releases or elsewhere; the recommended small-VPS setup)
#   -PruneMaps           with -Maps: after publishing, delete offline-MAP files
#                        under <root>/maps/v/ that catalog.json no longer lists
#                        (keeps one map version: for small disks). POI packs
#                        are never touched (their refresh tool retires them).
#   -MinFreeMB N         refuse to upload if the server would have less than
#                        N MB free afterwards (default 1024)
#   -DryRun              print what would be done; no connection, nothing changed
#
# ssh connections (= key passphrase prompts without ssh-agent): one per deploy;
# two when pack files are uploaded (the first asks the server which files it
# already has). They all come after the build, one right after the other.
# Everything goes in one tar stream; the server checks every file's SHA-256
# before anything goes live (deploy/qth-remote.sh apply).
#
# Examples:
#   .\deploy\deploy.ps1 -HostName qth@qth.example.org -Web
#   .\deploy\deploy.ps1 -HostName qth@qth.example.org -Maps -Subdir v/2026-12-20 -Verify
#   .\deploy\deploy.ps1 -HostName qth@qth.example.org -Maps -CatalogOnly   # maps on GitHub
#   # the same as -Web, in two steps:
#   .\deploy\build.ps1
#   .\deploy\upload.ps1 -HostName qth@qth.example.org
param(
    [string]$HostName = $env:QTH_DEPLOY_HOST,
    [int]$Port = $(if ($env:QTH_DEPLOY_PORT) { [int]$env:QTH_DEPLOY_PORT } else { 22 }),
    [string]$Identity = $env:QTH_DEPLOY_IDENTITY,
    [string[]]$SshOption = @(),
    [string]$Root = $(if ($env:QTH_DEPLOY_ROOT) { $env:QTH_DEPLOY_ROOT } else { '/home/qth' }),
    [switch]$Web,
    [switch]$SkipBuild,
    [string]$BaseHref = '/',
    [int]$Keep = 2,
    [switch]$Maps,
    [string]$MapsDir = 'dist\offline-maps\release',
    [string]$Subdir = '',
    [switch]$Verify,
    [switch]$PruneMaps,
    [switch]$CatalogOnly,
    [int]$MinFreeMB = 1024,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

function Stop-Deploy([string]$msg) { Write-Host $msg -ForegroundColor Red; exit 1 }

# Checked here too, so a mistake fails before a build of several minutes.
if (-not $HostName) { Stop-Deploy 'Missing -HostName USER@HOST (or QTH_DEPLOY_HOST).' }
if (-not ($Web -or $Maps)) { Stop-Deploy 'Nothing to do: give -Web and/or -Maps.' }
if ($Keep -lt 1) { Stop-Deploy '-Keep must be a positive number.' }
if ($MinFreeMB -lt 0) { Stop-Deploy '-MinFreeMB must not be negative.' }
if ($Root -notmatch '^/[A-Za-z0-9._/-]*$' -or $Root.Contains('..')) {
    Stop-Deploy '-Root must be an absolute path of letters, digits, . _ - and /.'
}
if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
    Stop-Deploy "ssh not found. Install the Windows 'OpenSSH Client' optional feature (Settings > Apps > Optional features)."
}

$upload = @{
    HostName  = $HostName
    Port      = $Port
    SshOption = $SshOption
    Root      = $Root
    Keep      = $Keep
    MapsDir   = $MapsDir
    Subdir    = $Subdir
    MinFreeMB = $MinFreeMB
}
if ($Identity) { $upload.Identity = $Identity }
foreach ($s in 'Maps', 'Verify', 'PruneMaps', 'CatalogOnly', 'DryRun') {
    if ((Get-Variable $s).Value) { $upload[$s] = $true }
}

# 1. Build (no ssh): a bundle under dist\deploy\.
if ($Web) {
    $build = @{ BaseHref = $BaseHref }
    if ($SkipBuild) { $build.SkipBuild = $true }
    if ($DryRun) { $build.DryRun = $true }
    & (Join-Path $PSScriptRoot 'build.ps1') @build
    if ($LASTEXITCODE -ne 0) { Stop-Deploy 'Build failed: nothing uploaded.' }
    $upload.Web = $true
    $out = Join-Path (Split-Path -Parent $PSScriptRoot) 'dist\deploy'
    if ($DryRun) {
        $upload.Bundle = Join-Path $out 'dry-run'   # not there: upload shows "none yet"
    } else {
        $upload.Bundle = Join-Path $out ([IO.File]::ReadAllText((Join-Path $out 'LATEST')).Trim())
    }
    Write-Host ''
}

# 2. Upload (all ssh happens here).
& (Join-Path $PSScriptRoot 'upload.ps1') @upload
exit $LASTEXITCODE

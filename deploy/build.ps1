# Builds the QTH Planner (web) into a self-contained deploy bundle. No ssh, no
# network to your server: run it whenever you like, then upload the bundle
# later with deploy\upload.ps1 (the only step that may ask for your ssh key's
# passphrase). deploy\deploy.ps1 -Web runs both in one go. docs/hosting.md section 3.
#
# Usage:
#   .\deploy\build.ps1 [-BaseHref PATH] [-SkipBuild] [-OutDir DIR] [-KeepBundles N] [-DryRun]
#
#   -BaseHref PATH   base href (default /)
#   -SkipBuild       bundle the existing build\web as it is (no flutter build)
#   -OutDir DIR      where bundles go (default dist\deploy; gitignored)
#   -KeepBundles N   bundles kept in -OutDir, newest first (default 3)
#   -DryRun          print the steps; build and write nothing
#
# Steps: scripts\build_web.ps1 -LocalCanvasKit; the CSP checks against
# deploy/nginx/qth.conf (CanvasKit location, inline-script hashes; warnings);
# dart tool/web_offline_manifest.dart (refuses a build unusable offline);
# web.tgz (without *.symbols) and its SHA-256.
#
# Output: <OutDir>\web-<UTC yyyyMMdd-HHmmss>\ with
#   web.tgz      the planner build
#   bundle.json  format, built_utc, commit, dirty, version, base_href,
#                local_canvaskit, sha256, tgz_bytes, web_bytes
# and <OutDir>\LATEST (one line: the newest bundle's directory name).
param(
    [string]$BaseHref = '/',
    [switch]$SkipBuild,
    [string]$OutDir = 'dist\deploy',
    [int]$KeepBundles = 3,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

function Stop-Build([string]$msg) { Write-Host $msg -ForegroundColor Red; exit 1 }

if (-not ($BaseHref.StartsWith('/') -and $BaseHref.EndsWith('/'))) { Stop-Build '-BaseHref must start and end with /' }
if ($KeepBundles -lt 1) { Stop-Build '-KeepBundles must be a positive number.' }

# Windows' own bsdtar (Windows 10 1803+); Git's GNU tar takes C:\ for a host name.
$tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
if (-not (Test-Path $tarExe)) {
    $t = Get-Command tar -ErrorAction SilentlyContinue
    if (-not $t) { Stop-Build 'tar not found (Windows 10 1803 or later has C:\Windows\System32\tar.exe).' }
    $tarExe = $t.Source
}

$repo = Split-Path -Parent $PSScriptRoot
$webDir = Join-Path $repo 'build\web'
$out = if ([IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $repo $OutDir }

# Output of a native command (stdout only, stderr discarded) or $null; never throws.
function Get-NativeOutput([string]$exe, [string[]]$argList) {
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = $argList -join ' '
        $psi.WorkingDirectory = $repo
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        $o = $p.StandardOutput.ReadToEnd()
        [void]$p.StandardError.ReadToEnd()
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { return $null }
        return $o.Trim()
    } catch { return $null }
}

# -- 1. Build ------------------------------------------------------------------
if (-not $SkipBuild) {
    Write-Host "+ scripts\build_web.ps1 -BaseHref $BaseHref -LocalCanvasKit"
    if (-not $DryRun) {
        & (Join-Path $repo 'scripts\build_web.ps1') -BaseHref $BaseHref -LocalCanvasKit
        if ($LASTEXITCODE -ne 0) { Stop-Build 'Web build failed.' }
    }
}
$index = Join-Path $webDir 'index.html'
if (-not $DryRun -and -not (Test-Path $index)) { Stop-Build "No build at $webDir (run without -SkipBuild)." }

# -- 2. Checks against the server's CSP (warnings) -----------------------------
$localCanvasKit = $true
if (Test-Path $index) {
    $boot = Join-Path $webDir 'flutter_bootstrap.js'
    if (Test-Path $boot) {
        $b = [IO.File]::ReadAllText($boot)
        if ($b.Contains('gstatic.com/flutter-canvaskit') -and -not $b.Contains('"useLocalCanvasKit":true')) {
            $localCanvasKit = $false
            Write-Warning ("This build loads CanvasKit from www.gstatic.com, which deploy/nginx/qth.conf's CSP " +
                'blocks. Rebuild with scripts\build_web.ps1 -LocalCanvasKit (drop -SkipBuild).')
        }
    }
    # Every inline <script> of index.html must be allowed by a CSP hash.
    $conf = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'nginx\qth.conf'))
    $html = [IO.File]::ReadAllText($index)
    $sha = [Security.Cryptography.SHA256]::Create()
    foreach ($m in [regex]::Matches($html, '<script>(.*?)</script>', 'Singleline')) {
        $h = [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($m.Groups[1].Value)))
        if (-not $conf.Contains("'sha256-$h'")) {
            Write-Warning ("index.html has an inline script whose hash is not in deploy/nginx/qth.conf's " +
                "Content-Security-Policy: add 'sha256-$h' to script-src (on the server too).")
        }
    }
}

# -- 3. Offline mode -----------------------------------------------------------
# offline_manifest.json + the stamped qth_sw.js must describe exactly this
# build (also after -SkipBuild or a hand-edited build\web; docs/hosting.md
# section 3.2). Idempotent; refuses a build that is unusable offline.
Write-Host "+ dart tool/web_offline_manifest.dart $webDir"
if (-not $DryRun) {
    Push-Location $repo
    try {
        dart tool/web_offline_manifest.dart $webDir
        if ($LASTEXITCODE -ne 0) { Stop-Build 'Offline manifest failed (see above): no bundle written.' }
    } finally {
        Pop-Location
    }
}

# -- 4. Pack -------------------------------------------------------------------
$built = (Get-Date).ToUniversalTime()
$name = 'web-' + $built.ToString('yyyyMMdd-HHmmss')
$dir = Join-Path $out $name
Write-Host "Packing $webDir -> $dir\web.tgz"
if ($DryRun) {
    Write-Host '(dry run: nothing was built or written)'
    exit 0
}
if (Test-Path $dir) { Stop-Build "$dir already exists (two builds in the same second?): run again." }
$part = "$dir.part"
if (Test-Path $part) { Remove-Item -Recurse -Force $part }
New-Item -ItemType Directory -Path $part | Out-Null
try {
    $tgz = Join-Path $part 'web.tgz'
    & $tarExe -czf $tgz --exclude '*.symbols' -C $webDir .
    if ($LASTEXITCODE -ne 0) { Stop-Build 'tar failed.' }
    $webBytes = [long](Get-ChildItem -Path $webDir -Recurse -File | Where-Object { $_.Name -notlike '*.symbols' } |
            Measure-Object -Property Length -Sum).Sum
    if ($webBytes -le 0) { Stop-Build "build\web is empty." }

    $git = Get-Command git -ErrorAction SilentlyContinue
    $commit = $null; $dirty = $null
    if ($git) {
        $commit = Get-NativeOutput $git.Source @('rev-parse', '--short=12', 'HEAD')
        $st = Get-NativeOutput $git.Source @('status', '--porcelain', '--untracked-files=no')
        if ($null -ne $st) { $dirty = ($st -ne '') }
    }
    if (-not $commit) { $commit = 'unknown' }
    $version = 'unknown'
    $vm = [regex]::Match([IO.File]::ReadAllText((Join-Path $repo 'pubspec.yaml')), '(?m)^version:\s*(\S+)')
    if ($vm.Success) { $version = $vm.Groups[1].Value }

    $info = [ordered]@{
        format          = 1
        kind            = 'qth-web'
        built_utc       = $built.ToString('yyyy-MM-ddTHH:mm:ssZ')
        commit          = $commit
        dirty           = $dirty
        version         = $version
        base_href       = $BaseHref
        local_canvaskit = $localCanvasKit
        sha256          = (Get-FileHash -Algorithm SHA256 -LiteralPath $tgz).Hash.ToLowerInvariant()
        tgz_bytes       = (Get-Item $tgz).Length
        web_bytes       = $webBytes
    }
    [IO.File]::WriteAllText((Join-Path $part 'bundle.json'), (($info | ConvertTo-Json) + "`n"),
        (New-Object Text.UTF8Encoding($false)))
    Rename-Item -Path $part -NewName $name
} catch {
    Remove-Item -Recurse -Force $part -ErrorAction SilentlyContinue
    throw
}
[IO.File]::WriteAllText((Join-Path $out 'LATEST'), "$name`n", (New-Object Text.UTF8Encoding($false)))

# Older bundles (names sort by time); unfinished *.part directories too.
Get-ChildItem -Path $out -Directory -Filter 'web-*' | Where-Object { $_.Name -like '*.part' } |
    ForEach-Object { Remove-Item -Recurse -Force $_.FullName -ErrorAction SilentlyContinue }
$all = @(Get-ChildItem -Path $out -Directory -Filter 'web-*' | Where-Object { $_.Name -match '^web-\d{8}-\d{6}$' } |
        Sort-Object Name -Descending)
if ($all.Count -gt $KeepBundles) {
    $all[$KeepBundles..($all.Count - 1)] | ForEach-Object {
        Remove-Item -Recurse -Force $_.FullName
        Write-Host "removed old bundle $($_.Name)"
    }
}

$dirtyText = if ($dirty) { ' (with uncommitted changes)' } else { '' }
Write-Host ''
Write-Host ("Bundle: $dir")
Write-Host ("  version $version, commit $commit$dirtyText, web.tgz {0:N1} MB, sha256 {1}" -f ($info.tgz_bytes / 1MB), $info.sha256)
Write-Host 'Upload it when you are ready (the only step that uses ssh):'
Write-Host '  .\deploy\upload.ps1 -HostName USER@HOST            # takes the latest bundle'
Write-Host "  .\deploy\upload.ps1 -HostName USER@HOST -Bundle $dir"

exit 0

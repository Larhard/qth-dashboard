# Deploys the QTH Planner (web) and/or offline map / POI packs to your own
# server over ssh (Windows OpenSSH client: ssh.exe / scp.exe). Server setup and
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
#   -Root DIR            remote root (or env QTH_DEPLOY_ROOT; default /var/www/qth)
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
#   -Verify              with -Maps: compare SHA-256 of the uploaded files
#   -CatalogOnly         with -Maps: upload only catalog.json (map files live on
#                        GitHub Releases or elsewhere; the recommended small-VPS setup)
#   -PruneMaps           with -Maps: after publishing, delete offline-MAP files
#                        under <root>/maps/v/ that catalog.json no longer lists
#                        (keeps one map version: for small disks). POI packs
#                        are never touched (their refresh tool retires them).
#   -MinFreeMB N         refuse to upload if the server would have less than
#                        N MB free afterwards (default 1024)
#   -DryRun              print what would be done, change nothing
#
# Examples:
#   .\deploy\deploy.ps1 -HostName deploy@qth.example.org -Web
#   .\deploy\deploy.ps1 -HostName deploy@qth.example.org -Maps -Subdir v/2026-12-20 -Verify
#   .\deploy\deploy.ps1 -HostName deploy@qth.example.org -Maps -CatalogOnly   # maps on GitHub
param(
    [string]$HostName = $env:QTH_DEPLOY_HOST,
    [int]$Port = $(if ($env:QTH_DEPLOY_PORT) { [int]$env:QTH_DEPLOY_PORT } else { 22 }),
    [string]$Identity = $env:QTH_DEPLOY_IDENTITY,
    [string[]]$SshOption = @(),
    [string]$Root = $(if ($env:QTH_DEPLOY_ROOT) { $env:QTH_DEPLOY_ROOT } else { '/var/www/qth' }),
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

if (-not $HostName) { Stop-Deploy 'Missing -HostName USER@HOST (or QTH_DEPLOY_HOST).' }
if (-not ($Web -or $Maps)) { Stop-Deploy 'Nothing to do: give -Web and/or -Maps.' }
if ($Keep -lt 1) { Stop-Deploy '-Keep must be a positive number.' }
if (-not $Root.StartsWith('/') -or $Root.Contains(' ')) { Stop-Deploy '-Root must be an absolute path without spaces.' }
$Subdir = $Subdir.Replace('\', '/').Trim('/')
if ($Subdir.Contains('..') -or $Subdir.Contains(' ')) { Stop-Deploy "-Subdir must not contain '..' or spaces." }
foreach ($exe in 'ssh', 'scp', 'tar') {
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) {
        Stop-Deploy "$exe not found. Install the Windows 'OpenSSH Client' optional feature (Settings > Apps > Optional features)."
    }
}

$repo = Split-Path -Parent $PSScriptRoot
$sshOpts = @('-p', "$Port")
$scpOpts = @('-P', "$Port", '-q')
if ($Identity) { $sshOpts += @('-i', $Identity); $scpOpts += @('-i', $Identity) }
foreach ($o in $SshOption) { $sshOpts += @('-o', $o); $scpOpts += @('-o', $o) }
$helper = "$Root/.deploy/qth-remote.sh"

function Invoke-Step([string]$exe, [string[]]$argList) {
    Write-Host "+ $exe $($argList -join ' ')"
    if ($DryRun) { return }
    & $exe @argList
    if ($LASTEXITCODE -ne 0) { Stop-Deploy "$exe failed (exit $LASTEXITCODE)." }
}
function Invoke-Remote([string[]]$argList) {
    Invoke-Step 'ssh' ($sshOpts + @($HostName, 'bash', $helper) + $argList)
}
function Get-RemoteOutput([string[]]$argList) {
    $out = & ssh @sshOpts $HostName bash $helper @argList
    if ($LASTEXITCODE -ne 0) { Stop-Deploy "ssh failed (exit $LASTEXITCODE)." }
    return @($out)
}

function Test-ServerSpace([long]$bytes) {
    if ($DryRun -or $bytes -le 0) { return }
    $free = [long](Get-RemoteOutput @('disk-free', $Root))[0]
    $need = $bytes + [long]$MinFreeMB * 1MB
    Write-Host ("Server: {0} MB free; this upload: {1} MB (+ {2} MB kept free)." -f [long]($free / 1MB), [long]($bytes / 1MB), $MinFreeMB)
    if ($free -lt $need) {
        Stop-Deploy ('Not enough disk space on the server - nothing uploaded. Free space (e.g. -PruneMaps on an ' +
            'earlier run, or delete old maps/v/<date>/ directories) or lower -MinFreeMB.')
    }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("qth-deploy-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    # The helper is copied with LF line endings (the checkout may have CRLF).
    $helperText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'qth-remote.sh')).Replace("`r`n", "`n")
    $helperLocal = Join-Path $tmp 'qth-remote.sh'
    [IO.File]::WriteAllText($helperLocal, $helperText, (New-Object Text.UTF8Encoding($false)))
    Invoke-Step 'ssh' ($sshOpts + @($HostName, "mkdir -p '$Root/.deploy' '$Root/releases' '$Root/maps'"))
    Invoke-Step 'scp' ($scpOpts + @($helperLocal, "${HostName}:$helper"))

    # -- Web planner ----------------------------------------------------------
    if ($Web) {
        $webDir = Join-Path $repo 'build\web'
        if (-not $SkipBuild) {
            Write-Host "+ scripts\build_web.ps1 -BaseHref $BaseHref -LocalCanvasKit"
            if (-not $DryRun) {
                & (Join-Path $repo 'scripts\build_web.ps1') -BaseHref $BaseHref -LocalCanvasKit
                if ($LASTEXITCODE -ne 0) { Stop-Deploy 'Web build failed.' }
            }
        }
        $index = Join-Path $webDir 'index.html'
        if (-not $DryRun -and -not (Test-Path $index)) { Stop-Deploy "No build at $webDir (run without -SkipBuild)." }
        if (Test-Path $index) {
            $boot = Join-Path $webDir 'flutter_bootstrap.js'
            if ((Test-Path $boot)) {
                $b = [IO.File]::ReadAllText($boot)
                if ($b.Contains('gstatic.com/flutter-canvaskit') -and -not $b.Contains('"useLocalCanvasKit":true')) {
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
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
        $tgz = Join-Path $tmp 'web.tgz'
        Write-Host "Packing $webDir ..."
        if (-not $DryRun) {
            & tar -czf $tgz --exclude '*.symbols' -C $webDir .
            if ($LASTEXITCODE -ne 0) { Stop-Deploy 'tar failed.' }
            # Unpacked size plus the .gz copies: roughly 1.5x the build.
            $webBytes = (Get-ChildItem -Path $webDir -Recurse -File | Where-Object { $_.Name -notlike '*.symbols' } |
                    Measure-Object -Property Length -Sum).Sum
            Test-ServerSpace ([long]($webBytes * 1.5))
        }
        Invoke-Step 'scp' ($scpOpts + @($tgz, "${HostName}:$Root/releases/web-$stamp.tgz"))
        Invoke-Remote @('activate-web', $Root, $stamp, "$Keep")
    }

    # -- Map / POI packs ------------------------------------------------------
    if ($Maps) {
        $src = if ([IO.Path]::IsPathRooted($MapsDir)) { $MapsDir } else { Join-Path $repo $MapsDir }
        if (-not (Test-Path $src -PathType Container)) { Stop-Deploy "No pack directory $src" }
        $src = (Resolve-Path $src).Path.TrimEnd('\')
        $prefix = if ($Subdir) { "$Subdir/" } else { '' }
        $dest = if ($Subdir) { "$Root/maps/$Subdir" } else { "$Root/maps" }

        $remoteList = @()
        if (-not $DryRun) { $remoteList = Get-RemoteOutput @('list-maps', $Root) }

        $files = @()
        if (-not $CatalogOnly) {
            $files = @(Get-ChildItem -Path $src -Recurse -File | Where-Object {
                    $_.Name -ne 'catalog.json' -and $_.Name -notlike '*.package.json' -and -not $_.Name.StartsWith('.')
                } | Sort-Object FullName)
        }
        $rel = @{}
        foreach ($f in $files) {
            $r = $f.FullName.Substring($src.Length + 1).Replace('\', '/')
            if ($r.Contains(' ')) { Stop-Deploy "File names with spaces are not supported: $r" }
            $rel[$f.FullName] = $r
        }
        $dirs = @($files | ForEach-Object { $d = [IO.Path]::GetDirectoryName($rel[$_.FullName].Replace('/', '\')); if ($d) { $prefix + $d.Replace('\', '/') } })
        if ($Subdir) { $dirs += $Subdir }
        $dirs = @($dirs | Sort-Object -Unique)
        if ($dirs.Count -gt 0) { Invoke-Remote (@('prepare-maps', $Root) + $dirs) }

        $todo = @(); [long]$total = 0
        foreach ($f in $files) {
            $r = $rel[$f.FullName]
            if ($remoteList -contains "$($f.Length) $prefix$r") {
                Write-Host "= $prefix$r (same size on the server, skipped)"
                continue
            }
            $todo += $f; $total += $f.Length
        }
        Test-ServerSpace $total
        foreach ($f in $todo) {
            $r = $rel[$f.FullName]
            Invoke-Step 'scp' ($scpOpts + @($f.FullName, "${HostName}:$dest/$r"))
        }

        if ($Verify -and $files.Count -gt 0) {
            Write-Host 'Verifying SHA-256 on the server ...'
            if (-not $DryRun) {
                $theirs = Get-RemoteOutput (@('sha256', $Root) + @($files | ForEach-Object { $prefix + $rel[$_.FullName] }))
                $bad = $false
                foreach ($f in $files) {
                    $ours = (Get-FileHash -Algorithm SHA256 -Path $f.FullName).Hash.ToLowerInvariant()
                    if ($theirs -notcontains "$ours  $prefix$($rel[$f.FullName])") {
                        Write-Host "MISMATCH: $prefix$($rel[$f.FullName])" -ForegroundColor Red
                        $bad = $true
                    }
                }
                if ($bad) { Stop-Deploy 'Upload damaged - catalog.json NOT published. Re-run to retry.' }
                Write-Host "All $($files.Count) files match."
            }
        }

        $catalog = Join-Path $src 'catalog.json'
        if (Test-Path $catalog) {
            Invoke-Step 'scp' ($scpOpts + @($catalog, "${HostName}:$Root/maps/.catalog.json.upload"))
            Invoke-Remote @('publish-catalog', $Root)
            Write-Host 'catalog.json part URLs point to:'
            [regex]::Matches([IO.File]::ReadAllText($catalog), '"url"\s*:\s*"([^"]*)"') |
                ForEach-Object { $_.Groups[1].Value -replace '/[^/]*$', '/' } |
                Group-Object | ForEach-Object { Write-Host ("  {0,5} {1}" -f $_.Count, $_.Name) }
        } else {
            Write-Host "No catalog.json in ${src}: pack files uploaded, catalogue unchanged."
        }
        if ($PruneMaps) { Invoke-Remote @('prune-maps', $Root) }
    }

    Write-Host 'Done.'
    if ($DryRun) { Write-Host '(dry run: nothing was changed)' }
} finally {
    Remove-Item -Recurse -Force -Path $tmp -ErrorAction SilentlyContinue
}

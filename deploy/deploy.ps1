# Deploys the QTH Planner (web) and/or offline map / POI packs to your own
# server over ssh (Windows OpenSSH client ssh.exe, Windows tar.exe). Server
# setup and nginx config: docs/hosting.md, deploy/nginx/qth.conf.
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
# already has). Everything goes in one tar stream; the server checks every
# file's SHA-256 before anything goes live (deploy/qth-remote.sh apply).
#
# Examples:
#   .\deploy\deploy.ps1 -HostName qth@qth.example.org -Web
#   .\deploy\deploy.ps1 -HostName qth@qth.example.org -Maps -Subdir v/2026-12-20 -Verify
#   .\deploy\deploy.ps1 -HostName qth@qth.example.org -Maps -CatalogOnly   # maps on GitHub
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

if (-not $HostName) { Stop-Deploy 'Missing -HostName USER@HOST (or QTH_DEPLOY_HOST).' }
if (-not ($Web -or $Maps)) { Stop-Deploy 'Nothing to do: give -Web and/or -Maps.' }
if ($Keep -lt 1) { Stop-Deploy '-Keep must be a positive number.' }
if ($MinFreeMB -lt 0) { Stop-Deploy '-MinFreeMB must not be negative.' }
if ($Root -notmatch '^/[A-Za-z0-9._/-]*$' -or $Root.Contains('..')) {
    Stop-Deploy '-Root must be an absolute path of letters, digits, . _ - and /.'
}
$Subdir = $Subdir.Replace('\', '/').Trim('/')
if ($Subdir.Contains('..') -or $Subdir.Contains(' ')) { Stop-Deploy "-Subdir must not contain '..' or spaces." }

$sshExe = Get-Command ssh -ErrorAction SilentlyContinue
if (-not $sshExe) {
    Stop-Deploy "ssh not found. Install the Windows 'OpenSSH Client' optional feature (Settings > Apps > Optional features)."
}
$sshExe = $sshExe.Source
# Windows' own bsdtar (Windows 10 1803+); Git's GNU tar takes C:\ for a host name.
$tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
if (-not (Test-Path $tarExe)) {
    $t = Get-Command tar -ErrorAction SilentlyContinue
    if (-not $t) { Stop-Deploy 'tar not found (Windows 10 1803 or later has C:\Windows\System32\tar.exe).' }
    $tarExe = $t.Source
}

$repo = Split-Path -Parent $PSScriptRoot
$sshOpts = @('-p', "$Port")
if ($Identity) { $sshOpts += @('-i', $Identity) }
foreach ($o in $SshOption) { $sshOpts += @('-o', $o) }
$helper = "$Root/.deploy/qth-remote.sh"
$minFreeBytes = [long]$MinFreeMB * 1MB

# Every connection installs the helper (with LF line endings, as base64 in the
# command line, so stdin stays free for the upload) and runs one command.
$helperText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'qth-remote.sh')).Replace("`r`n", "`n")
$helperB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($helperText))
function Get-RemoteCommand([string[]]$argList) {
    "umask 022 && mkdir -p $Root/.deploy && echo $helperB64 | base64 -d > $helper.`$`$ && " +
    "mv -f $helper.`$`$ $helper && exec bash $helper proto=2 $($argList -join ' ')"
}
function Show-Remote([string[]]$argList) {
    Write-Host "+ ssh $($sshOpts -join ' ') $HostName '<install $helper> && bash $helper $($argList -join ' ')'"
}
function Get-FileSha256([string]$path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant() }

# One argument for CreateProcess (the rules of CommandLineToArgvW / the C runtime).
function ConvertTo-NativeArg([string]$s) {
    if ($s -ne '' -and $s -notmatch '[\s"]') { return $s }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $s.ToCharArray()) {
        if ($ch -eq [char]92) { $bs++; continue }
        if ($ch -eq [char]34) { [void]$sb.Append([char]92, 2 * $bs + 1) } elseif ($bs -gt 0) { [void]$sb.Append([char]92, $bs) }
        $bs = 0
        [void]$sb.Append($ch)
    }
    if ($bs -gt 0) { [void]$sb.Append([char]92, 2 * $bs) }
    [void]$sb.Append('"')
    return $sb.ToString()
}
function New-NativeProcess([string]$exe, [string[]]$argList, [bool]$redirectIn, [bool]$redirectOut) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = ($argList | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $redirectIn
    $psi.RedirectStandardOutput = $redirectOut
    return [Diagnostics.Process]::Start($psi)
}

# tar.exe | ssh.exe, binary-safe: PowerShell 5.1's own pipe re-encodes bytes as
# text, so the bytes are copied between the two processes' streams here. ssh
# keeps the console, so a passphrase prompt still works.
function Invoke-TarToSsh([string[]]$tarArgs, [string]$remoteCmd) {
    # .NET writes the console input encoding's preamble into a redirected stdin
    # as soon as the process starts: with code page 65001 that is a UTF-8 BOM in
    # front of the tar stream. Use an encoding without one while starting ssh.
    $oldEnc = [Console]::InputEncoding
    try { [Console]::InputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
    if ([Console]::InputEncoding.GetPreamble().Length -ne 0) {
        Stop-Deploy 'Cannot start ssh with a clean stdin in this console (code page 65001). Run chcp 437 first.'
    }
    $tar = New-NativeProcess $tarExe $tarArgs $false $true
    try {
        $ssh = New-NativeProcess $sshExe ($sshOpts + @($HostName, $remoteCmd)) $true $false
    } finally {
        try { [Console]::InputEncoding = $oldEnc } catch { }
    }
    $copyFailed = $false
    try {
        $tar.StandardOutput.BaseStream.CopyTo($ssh.StandardInput.BaseStream, 1MB)
    } catch {
        $copyFailed = $true   # ssh ended early (e.g. the server refused): its exit code says why
    }
    try { $ssh.StandardInput.Close() } catch { }
    $ssh.WaitForExit()
    if ($copyFailed -and -not $tar.HasExited) { try { $tar.Kill() } catch { } }
    $tar.WaitForExit()
    if ($ssh.ExitCode -ne 0) { return $ssh.ExitCode }
    if ($tar.ExitCode -ne 0 -or $copyFailed) { return 1 }
    return 0
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("qth-deploy-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $tmp '.qth-deploy') | Out-Null
try {
    $manifest = New-Object Collections.Generic.List[string]
    $manifest.Add('qth-deploy 1')
    $payload = @('.qth-deploy/manifest')   # paths under $tmp
    [long]$need = 0                         # bytes the server needs for this deploy

    # -- Web planner (built and checked locally) ------------------------------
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
        # Offline mode (docs/hosting.md section 3.2): offline_manifest.json + the
        # stamped qth_sw.js must describe exactly this build (also after
        # -SkipBuild or a hand-edited build\web). Idempotent; refuses a build
        # that is unusable offline.
        Write-Host "+ dart tool/web_offline_manifest.dart $webDir"
        if (-not $DryRun) {
            Push-Location $repo
            try {
                dart tool/web_offline_manifest.dart $webDir
                if ($LASTEXITCODE -ne 0) { Stop-Deploy 'Offline manifest failed (see above): nothing deployed.' }
            } finally {
                Pop-Location
            }
        }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
        $tgz = Join-Path $tmp '.qth-deploy\web.tgz'
        Write-Host "Packing $webDir ..."
        if (-not $DryRun) {
            & $tarExe -czf $tgz --exclude '*.symbols' -C $webDir .
            if ($LASTEXITCODE -ne 0) { Stop-Deploy 'tar failed.' }
            # On the server: the .tgz, the unpacked build and its .gz copies (~1.5x the build).
            $webBytes = (Get-ChildItem -Path $webDir -Recurse -File | Where-Object { $_.Name -notlike '*.symbols' } |
                    Measure-Object -Property Length -Sum).Sum
            $need += (Get-Item $tgz).Length + [long]($webBytes * 1.5)
            $manifest.Add("web $(Get-FileSha256 $tgz) $stamp $Keep")
        }
        $payload += '.qth-deploy/web.tgz'
    }

    # -- Map / POI packs ------------------------------------------------------
    $todo = @(); $catalogArgs = @()
    if ($Maps) {
        $src = if ([IO.Path]::IsPathRooted($MapsDir)) { $MapsDir } else { Join-Path $repo $MapsDir }
        if (-not (Test-Path $src -PathType Container)) { Stop-Deploy "No pack directory $src" }
        $src = (Resolve-Path $src).Path.TrimEnd('\')
        $prefix = if ($Subdir) { "$Subdir/" } else { '' }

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
            if ($r.StartsWith('.')) { Stop-Deploy "Paths starting with '.' are not supported: $r" }
            $rel[$f.FullName] = $r
        }

        # Step 1 (only when there are pack files): which files does the server have?
        $remoteList = @()
        if ($files.Count -gt 0) {
            Show-Remote @('preflight', $Root)
            if (-not $DryRun) {
                $remoteList = @(& $sshExe @sshOpts $HostName (Get-RemoteCommand @('preflight', $Root)))
                if ($LASTEXITCODE -ne 0) { Stop-Deploy "Could not reach the server (ssh exit $LASTEXITCODE; nothing changed)." }
            }
        }

        [long]$total = 0
        foreach ($f in $files) {
            $r = $rel[$f.FullName]
            if ($remoteList -contains "file $($f.Length) $prefix$r") {
                Write-Host "= $prefix$r (same size on the server, skipped)"
                if ($Verify -and -not $DryRun) { $manifest.Add("check $(Get-FileSha256 $f.FullName) $prefix$r") }
                continue
            }
            Write-Host ("> $prefix$r ({0} MB)" -f [long]($f.Length / 1MB))
            $todo += $r; $total += $f.Length
            if (-not $DryRun) { $manifest.Add("map $(Get-FileSha256 $f.FullName) $r $prefix$r") }
        }
        $need += $total

        $catalog = Join-Path $src 'catalog.json'
        if (Test-Path $catalog) {
            $catalogArgs = @('catalog.json')
            $need += (Get-Item $catalog).Length
            if (-not $DryRun) { $manifest.Add("catalog $(Get-FileSha256 $catalog)") }
        } else {
            Write-Host "No catalog.json in ${src}: pack files uploaded, catalogue unchanged."
        }
        if ($PruneMaps) { $manifest.Add('prune-maps') }

        $freeLine = @($remoteList | Where-Object { $_ -match '^free \d+$' } | Select-Object -First 1)
        if ($freeLine.Count -gt 0) {
            $free = [long]($freeLine[0].Substring(5))
            if ($free -lt $need + $minFreeBytes) {
                Write-Host ("Server: {0} MB free; this upload: {1} MB (+ {2} MB kept free)." -f [long]($free / 1MB), [long]($need / 1MB), $MinFreeMB)
                Stop-Deploy ('Not enough disk space on the server - nothing uploaded. Free space (e.g. -PruneMaps on an ' +
                    'earlier run, or delete old maps/v/<date>/ directories) or lower -MinFreeMB.')
            }
        }
    }
    $manifest.Add('end')
    [IO.File]::WriteAllText((Join-Path $tmp '.qth-deploy\manifest'), (($manifest -join "`n") + "`n"),
        (New-Object Text.UTF8Encoding($false)))

    if (-not $Web -and $todo.Count -eq 0 -and $catalogArgs.Count -eq 0 -and -not $PruneMaps -and -not $Verify) {
        Write-Host 'Nothing to upload.'
        exit 0
    }

    # Step 2: one tar stream (manifest, web build, pack files, catalog.json last)
    # into one ssh connection; the server checks it all, then switches.
    $tarArgs = @('-cf', '-', '-C', $tmp) + $payload
    if ($todo.Count -gt 0 -or $catalogArgs.Count -gt 0) { $tarArgs += @('-C', $src) + $todo + $catalogArgs }
    $applyArgs = @('apply', $Root, "$need", "$minFreeBytes")
    Write-Host "+ tar $($tarArgs -join ' ') |"
    Show-Remote $applyArgs
    if (-not $DryRun) {
        $rc = Invoke-TarToSsh $tarArgs (Get-RemoteCommand $applyArgs)
        if ($rc -ne 0) {
            Stop-Deploy ("Deploy failed (exit $rc). Unless the server listed a switch above (web: / catalogue " +
                'published), the live site is unchanged. Re-run to retry (the upload restarts from the beginning).')
        }
    }

    if ($catalogArgs.Count -gt 0) {
        Write-Host 'catalog.json part URLs point to:'
        [regex]::Matches([IO.File]::ReadAllText($catalog), '"url"\s*:\s*"([^"]*)"') |
            ForEach-Object { $_.Groups[1].Value -replace '/[^/]*$', '/' } |
            Group-Object | ForEach-Object { Write-Host ("  {0,5} {1}" -f $_.Count, $_.Name) }
    }

    Write-Host 'Done.'
    if ($DryRun) { Write-Host '(dry run: nothing was changed)' }
} finally {
    Remove-Item -Recurse -Force -Path $tmp -ErrorAction SilentlyContinue
}

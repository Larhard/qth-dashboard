# Uploads a web bundle made by deploy\build.ps1 and/or offline map / POI packs
# to your own server over ssh (Windows OpenSSH client ssh.exe, Windows
# tar.exe). Builds nothing. Server setup and nginx config: docs/hosting.md,
# deploy/nginx/qth.conf.
#
# Usage:
#   .\deploy\upload.ps1 -HostName USER@HOST [-Web] [-Bundle DIR] [-Maps] [-Android] [options]
#
#   -HostName USER@HOST  ssh destination (or env QTH_DEPLOY_HOST). Use an ssh
#                        key (ssh-agent / ~\.ssh\config); this script stores
#                        no credentials.
#   -Port N              ssh port (or env QTH_DEPLOY_PORT; default 22)
#   -Identity FILE       ssh private key file (or env QTH_DEPLOY_IDENTITY)
#   -SshOption OPT,...   extra `ssh -o OPT`, e.g. StrictHostKeyChecking=accept-new
#   -Root DIR            remote root (or env QTH_DEPLOY_ROOT; default /home/qth)
#   -Web                 switch <root>/web to the bundle atomically (the
#                        default when none of -Web, -Maps, -Android is given)
#   -Android             publish the Android app bundle (deploy\build_android.ps1;
#                        scripts\release.ps1 makes it) to <root>/android/, served at
#                        https://<host>/android/: the APK, its download page,
#                        latest.json and the stable link qth-dashboard.apk
#   -AndroidBundle DIR   with -Android: the bundle directory; default: the latest
#   -KeepApks N          with -Android: APKs kept on the server (default 2)
#   -AllowDebugSigned    with -Android: publish an APK signed with the debug key
#                        (refused by default: docs/android-distribution.md)
#   -Bundle PATH         with -Web: the bundle directory (or its bundle.json /
#                        web.tgz); default: the latest one in -BundleDir
#   -BundleDir DIR       where deploy\build.ps1 puts bundles (default dist\deploy)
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
# ssh connections (= key passphrase prompts without ssh-agent): one; two when
# pack files are uploaded (the first asks the server which files it already
# has). All local work (reading the bundle, hashing pack files) happens before
# the first connection and the two connections follow each other directly, so
# every prompt comes at the start; the rest runs unattended. With the key in
# ssh-agent there is no prompt at all: the script says at the start whether
# the agent holds a key, and how to set it up if not.
# Everything goes in one tar stream; the server checks every file's SHA-256
# before anything goes live (deploy/qth-remote.sh apply).
#
# Examples:
#   .\deploy\upload.ps1 -HostName qth@qth.example.org                 # latest web bundle
#   .\deploy\upload.ps1 -HostName qth@qth.example.org -Web -Bundle dist\deploy\web-20261224-101500
#   .\deploy\upload.ps1 -HostName qth@qth.example.org -Maps -Subdir v/2026-12-20 -Verify
#   .\deploy\upload.ps1 -HostName qth@qth.example.org -Maps -CatalogOnly   # maps on GitHub
#   .\deploy\upload.ps1 -HostName qth@qth.example.org -Android             # latest APK + page
param(
    [string]$HostName = $env:QTH_DEPLOY_HOST,
    [int]$Port = $(if ($env:QTH_DEPLOY_PORT) { [int]$env:QTH_DEPLOY_PORT } else { 22 }),
    [string]$Identity = $env:QTH_DEPLOY_IDENTITY,
    [string[]]$SshOption = @(),
    [string]$Root = $(if ($env:QTH_DEPLOY_ROOT) { $env:QTH_DEPLOY_ROOT } else { '/home/qth' }),
    [switch]$Web,
    [string]$Bundle = '',
    [string]$BundleDir = 'dist\deploy',
    [int]$Keep = 2,
    [switch]$Maps,
    [string]$MapsDir = 'dist\offline-maps\release',
    [string]$Subdir = '',
    [switch]$Verify,
    [switch]$PruneMaps,
    [switch]$CatalogOnly,
    [switch]$Android,
    [string]$AndroidBundle = '',
    [int]$KeepApks = 2,
    [switch]$AllowDebugSigned,
    [int]$MinFreeMB = 1024,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

function Stop-Deploy([string]$msg) { Write-Host $msg -ForegroundColor Red; exit 1 }

if (-not $HostName) { Stop-Deploy 'Missing -HostName USER@HOST (or QTH_DEPLOY_HOST).' }
if (-not ($Web -or $Maps -or $Android)) { $Web = $true }
if ($KeepApks -lt 1) { Stop-Deploy '-KeepApks must be a positive number.' }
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
function Resolve-RepoPath([string]$p) { if ([IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $repo $p } }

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
function New-NativeProcess([string]$exe, [string[]]$argList, [bool]$redirectIn, [bool]$redirectOut, [bool]$redirectErr = $false) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = ($argList | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $redirectIn
    $psi.RedirectStandardOutput = $redirectOut
    $psi.RedirectStandardError = $redirectErr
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

# ssh-agent: 0 = holds a key, 1 = running without a key, 2 = not reachable.
# Read-only (`ssh-add -l`); this script never changes the agent or a service.
function Get-AgentState {
    $add = Join-Path (Split-Path -Parent $sshExe) 'ssh-add.exe'
    if (-not (Test-Path $add)) {
        $c = Get-Command ssh-add -ErrorAction SilentlyContinue
        if (-not $c) { return 2 }
        $add = $c.Source
    }
    try {
        $p = New-NativeProcess $add @('-l') $false $true $true
        [void]$p.StandardOutput.ReadToEnd(); [void]$p.StandardError.ReadToEnd()
        $p.WaitForExit()
        if ($p.ExitCode -eq 0) { return 0 }
        if ($p.ExitCode -eq 1) { return 1 }
    } catch { }
    return 2
}

# SHA-256 of pack files, cached by path + size + mtime in <BundleDir>\sha256-cache.tsv
# (re-uploads of multi-GB packs then hash nothing). A stale entry cannot
# publish a bad file: the server checks every file against these hashes.
$shaCachePath = Join-Path (Resolve-RepoPath $BundleDir) 'sha256-cache.tsv'
$shaCache = @{}
$shaCacheDirty = $false
if (Test-Path $shaCachePath) {
    foreach ($line in [IO.File]::ReadAllLines($shaCachePath)) {
        $p = $line.Split("`t")
        if ($p.Count -eq 4) { $shaCache[$p[3]] = $p }
    }
}
function Get-PackSha256([IO.FileInfo]$f) {
    $key = $f.FullName
    $e = $shaCache[$key]
    if ($e -and $e[1] -eq "$($f.Length)" -and $e[2] -eq "$($f.LastWriteTimeUtc.Ticks)") { return $e[0] }
    Write-Host ("  hashing {0} ({1} MB)" -f $f.Name, [long]($f.Length / 1MB))
    $h = Get-FileSha256 $f.FullName
    $shaCache[$key] = @($h, "$($f.Length)", "$($f.LastWriteTimeUtc.Ticks)", $key)
    $script:shaCacheDirty = $true
    return $h
}
function Save-ShaCache {
    if (-not $script:shaCacheDirty) { return }
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $shaCachePath) | Out-Null
        $lines = $shaCache.Values | Where-Object { Test-Path -LiteralPath $_[3] } | ForEach-Object { $_ -join "`t" }
        [IO.File]::WriteAllLines($shaCachePath, [string[]]@($lines))
    } catch {
        Write-Warning "Could not write $shaCachePath (only a cache): $_"
    }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("qth-deploy-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $tmp '.qth-deploy') | Out-Null
try {
    $manifest = New-Object Collections.Generic.List[string]
    $manifest.Add('qth-deploy 1')
    $payload = @('.qth-deploy/manifest')   # paths under $tmp
    [long]$need = 0                         # bytes the server needs for this deploy

    # -- Web bundle (from deploy\build.ps1) -----------------------------------
    $tgz = $null
    if ($Web) {
        if ($Bundle) {
            $bdir = Resolve-RepoPath $Bundle
            if (Test-Path $bdir -PathType Leaf) { $bdir = Split-Path -Parent $bdir }
        } else {
            $latest = Join-Path (Resolve-RepoPath $BundleDir) 'LATEST'
            if (Test-Path $latest) {
                $bdir = Join-Path (Resolve-RepoPath $BundleDir) ([IO.File]::ReadAllText($latest).Trim())
            } else {
                $bdir = $null
            }
        }
        $info = $null
        if ($bdir -and (Test-Path (Join-Path $bdir 'bundle.json'))) {
            $info = [IO.File]::ReadAllText((Join-Path $bdir 'bundle.json')) | ConvertFrom-Json
            $tgz = Join-Path $bdir 'web.tgz'
        }
        if (-not $info) {
            if ($DryRun) {
                Write-Host 'Web bundle: (none yet; the build step makes one)'
            } else {
                $where = if ($bdir) { $bdir } else { Resolve-RepoPath $BundleDir }
                Stop-Deploy "No web bundle at $where. Build one first: .\deploy\build.ps1"
            }
        } else {
            if ($info.kind -ne 'qth-web' -or [int]$info.format -ne 1) { Stop-Deploy "$bdir is not a QTH web bundle (format 1)." }
            if (-not (Test-Path $tgz)) { Stop-Deploy "$tgz is missing." }
            if ((Get-Item $tgz).Length -ne [long]$info.tgz_bytes) { Stop-Deploy "$tgz does not match its bundle.json (size): build again." }
            $built = [DateTime]::Parse($info.built_utc, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
            $age = (Get-Date).ToUniversalTime() - $built
            $ageText = if ($age.TotalHours -ge 48) { '{0:N0} days' -f $age.TotalDays }
                elseif ($age.TotalMinutes -ge 90) { '{0:N0} hours' -f $age.TotalHours }
                else { '{0:N0} min' -f [Math]::Max(0, $age.TotalMinutes) }
            $dirtyText = if ($info.dirty) { ' + uncommitted changes' } else { '' }
            Write-Host "Web bundle: $bdir"
            Write-Host ("  version {0}, commit {1}{2}, built {3} ({4} ago), base href {5}, web.tgz {6:N1} MB" -f
                $info.version, $info.commit, $dirtyText, $info.built_utc, $ageText, $info.base_href, ($info.tgz_bytes / 1MB))
            $git = Get-Command git -ErrorAction SilentlyContinue
            if ($git -and $info.commit -ne 'unknown') {
                try {
                    $gp = New-NativeProcess $git.Source @('-C', $repo, 'rev-parse', '--short=12', 'HEAD') $false $true $true
                    $head = $gp.StandardOutput.ReadToEnd().Trim(); [void]$gp.StandardError.ReadToEnd(); $gp.WaitForExit()
                    if ($gp.ExitCode -eq 0 -and $head -and $head -ne $info.commit) {
                        Write-Warning "The bundle was built from $($info.commit); the checkout is now at $head."
                    }
                } catch { }
            }
            if (-not $info.local_canvaskit) {
                Write-Warning "This bundle loads CanvasKit from www.gstatic.com, which deploy/nginx/qth.conf's CSP blocks."
            }
            # On the server: the .tgz, the unpacked build and its .gz copies (~1.5x the build).
            $need += [long]$info.tgz_bytes + [long]([long]$info.web_bytes * 1.5)
            if (-not $DryRun) { Copy-Item -LiteralPath $tgz -Destination (Join-Path $tmp '.qth-deploy\web.tgz') }
            # The release name is the upload time, so the same bundle can be uploaded again.
            $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
            $manifest.Add("web $($info.sha256) $stamp $Keep")
        }
        $payload += '.qth-deploy/web.tgz'
    }

    # -- Android app bundle (from deploy\build_android.ps1) ---------------------
    if ($Android) {
        if ($AndroidBundle) {
            $adir = Resolve-RepoPath $AndroidBundle
            if (Test-Path $adir -PathType Leaf) { $adir = Split-Path -Parent $adir }
        } else {
            $alatest = Join-Path (Resolve-RepoPath $BundleDir) 'LATEST_ANDROID'
            $adir = if (Test-Path $alatest) { Join-Path (Resolve-RepoPath $BundleDir) ([IO.File]::ReadAllText($alatest).Trim()) } else { $null }
        }
        if (-not $adir -or -not (Test-Path (Join-Path $adir 'bundle.json'))) {
            Stop-Deploy 'No Android bundle. Make one: scripts\release.ps1 (or .\deploy\build_android.ps1 for an existing APK).'
        }
        $ainfo = [IO.File]::ReadAllText((Join-Path $adir 'bundle.json')) | ConvertFrom-Json
        if ($ainfo.kind -ne 'qth-android' -or [int]$ainfo.format -ne 1) { Stop-Deploy "$adir is not a QTH Android bundle (format 1)." }
        $apkPath = Join-Path $adir $ainfo.file
        foreach ($f in @($apkPath, (Join-Path $adir 'index.html'), (Join-Path $adir 'latest.json'))) {
            if (-not (Test-Path -LiteralPath $f)) { Stop-Deploy "$f is missing: build the bundle again." }
        }
        if ((Get-Item -LiteralPath $apkPath).Length -ne [long]$ainfo.bytes) { Stop-Deploy "$apkPath does not match its bundle.json (size)." }
        if ($ainfo.debug_signed -and -not $AllowDebugSigned) {
            Stop-Deploy ("$($ainfo.file) is signed with the DEBUG key: not published. Phones only update an app signed " +
                'with the same key, so publishing it now would force everyone to uninstall when the real key comes. ' +
                'Create the release key (docs/android-distribution.md) and release again - or pass -AllowDebugSigned.')
        }
        Write-Host "Android bundle: $adir"
        Write-Host ("  version {0}, {1:N1} MB, commit {2}{3}" -f $ainfo.version, ($ainfo.bytes / 1MB), $ainfo.commit,
            $(if ($ainfo.debug_signed) { ', DEBUG-signed' } else { '' }))
        if (-not $DryRun) {
            $ad = Join-Path $tmp '.qth-deploy\android'
            New-Item -ItemType Directory -Path $ad | Out-Null
            Copy-Item -LiteralPath $apkPath -Destination (Join-Path $ad $ainfo.file)
            Copy-Item -LiteralPath (Join-Path $adir 'index.html') -Destination $ad
            Copy-Item -LiteralPath (Join-Path $adir 'latest.json') -Destination $ad
            # Hashes of the copies themselves: the server checks exactly these.
            $manifest.Add("apk $(Get-FileSha256 (Join-Path $ad $ainfo.file)) $($ainfo.file) $KeepApks")
            $manifest.Add("apk-page $(Get-FileSha256 (Join-Path $ad 'index.html'))")
            $manifest.Add("apk-latest $(Get-FileSha256 (Join-Path $ad 'latest.json'))")
        }
        $need += [long]$ainfo.bytes
        $payload += '.qth-deploy/android'
    }

    # -- Map / POI packs: everything local first ------------------------------
    $todo = @(); $catalogArgs = @(); $files = @(); $rel = @{}; $shaOf = @{}
    if ($Maps) {
        $src = Resolve-RepoPath $MapsDir
        if (-not (Test-Path $src -PathType Container)) { Stop-Deploy "No pack directory $src" }
        $src = (Resolve-Path $src).Path.TrimEnd('\')
        $prefix = if ($Subdir) { "$Subdir/" } else { '' }

        if (-not $CatalogOnly) {
            $files = @(Get-ChildItem -Path $src -Recurse -File | Where-Object {
                    $_.Name -ne 'catalog.json' -and $_.Name -notlike '*.package.json' -and -not $_.Name.StartsWith('.')
                } | Sort-Object FullName)
        }
        foreach ($f in $files) {
            $r = $f.FullName.Substring($src.Length + 1).Replace('\', '/')
            if ($r.Contains(' ')) { Stop-Deploy "File names with spaces are not supported: $r" }
            if ($r.StartsWith('.')) { Stop-Deploy "Paths starting with '.' are not supported: $r" }
            $rel[$f.FullName] = $r
        }
        $catalog = Join-Path $src 'catalog.json'
    }

    # -- ssh-agent (read-only check), then the connections ----------------------
    $connections = 1 + $(if ($files.Count -gt 0) { 1 } else { 0 })
    if (-not $DryRun) {
        switch (Get-AgentState) {
            0 { Write-Host "ssh-agent holds a key: no passphrase prompt expected ($connections ssh connection(s))." }
            1 {
                Write-Host ("ssh-agent is running but holds no key: a key with a passphrase asks for it on each of the " +
                    "$connections ssh connection(s). To be asked never, run once: ssh-add") -ForegroundColor Yellow
            }
            default {
                Write-Host ("ssh-agent is not running: a key with a passphrase asks for it on each of the $connections " +
                    'ssh connection(s). To be asked never, set the agent up once ' +
                    '(docs/hosting.md section 3.1):') -ForegroundColor Yellow
                Write-Host '  # administrator PowerShell:'
                Write-Host '  Get-Service ssh-agent | Set-Service -StartupType Automatic; Start-Service ssh-agent'
                Write-Host '  # then as yourself (the key stays loaded across reboots):'
                Write-Host '  ssh-add'
            }
        }
    }

    # Hash every pack file now, before any ssh connection, so the two
    # connections (and their passphrase prompts) follow each other directly.
    if ($files.Count -gt 0 -and -not $DryRun) {
        Write-Host "SHA-256 of $($files.Count) pack file(s) (cached in $shaCachePath) ..."
        foreach ($f in $files) { $shaOf[$f.FullName] = Get-PackSha256 $f }
        Save-ShaCache
    }
    if (-not $DryRun) { Write-Host "Connecting to $HostName ($connections ssh connection(s)) ..." }

    if ($Maps) {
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
                if ($Verify -and -not $DryRun) { $manifest.Add("check $($shaOf[$f.FullName]) $prefix$r") }
                continue
            }
            Write-Host ("> $prefix$r ({0} MB)" -f [long]($f.Length / 1MB))
            $todo += $r; $total += $f.Length
            if (-not $DryRun) { $manifest.Add("map $($shaOf[$f.FullName]) $r $prefix$r") }
        }
        $need += $total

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

    if (-not $Web -and -not $Android -and $todo.Count -eq 0 -and $catalogArgs.Count -eq 0 -and -not $PruneMaps -and -not $Verify) {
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
            if ($files.Count -gt 0) {
                Write-Host "A MISMATCH twice for the same file: delete $shaCachePath (cached hashes) and re-run."
            }
            Stop-Deploy ("Upload failed (exit $rc). Unless the server listed a switch above (web: / catalogue " +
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
exit 0

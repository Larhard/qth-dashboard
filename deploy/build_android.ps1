# Packs a release APK (from scripts\release.ps1) into an Android deploy bundle
# for https://<server>/android/: the APK, its download page and latest.json.
# Builds nothing and needs no network; upload it with
#   .\deploy\upload.ps1 -HostName USER@HOST -Android
# scripts\release.ps1 runs this at its end. docs/android-distribution.md.
#
# Usage:
#   .\deploy\build_android.ps1 [-Apk FILE] [-OutDir DIR] [-KeepBundles N]
#
#   -Apk FILE        the APK (default: the newest dist\qth_dashboard-v*.apk)
#   -OutDir DIR      where bundles go (default dist\deploy; gitignored)
#   -KeepBundles N   Android bundles kept in -OutDir, newest first (default 3)
#
# Output: <OutDir>\android-<UTC yyyyMMdd-HHmmss>\ with
#   qth-dashboard-<version>.apk   the APK (name used on the server)
#   index.html                    deploy/android/index.html filled in
#   latest.json                   version, version_code, file, bytes, sha256,
#                                 min_sdk, cert_sha256, released (machine-readable;
#                                 a future in-app "check for updates" reads it)
#   bundle.json                   kind qth-android, format 1, the same facts +
#                                 commit, debug_signed
# and <OutDir>\LATEST_ANDROID (the newest bundle's directory name).
param(
    [string]$Apk = '',
    [string]$OutDir = 'dist\deploy',
    [int]$KeepBundles = 3
)
$ErrorActionPreference = 'Stop'
function Stop-Build([string]$msg) { Write-Host $msg -ForegroundColor Red; exit 1 }

$repo = Split-Path -Parent $PSScriptRoot
$out = if ([IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $repo $OutDir }
if ($KeepBundles -lt 1) { Stop-Build '-KeepBundles must be a positive number.' }

# -- The APK -------------------------------------------------------------------
if ($Apk) {
    $apkFile = Get-Item -LiteralPath $Apk
} else {
    # Newest by version code (the +N of the name), not by file time.
    $apkFile = Get-ChildItem (Join-Path $repo 'dist') -Filter 'qth_dashboard-v*.apk' -File -ErrorAction SilentlyContinue |
        Sort-Object { if ($_.Name -match '\+(\d+)\.apk$') { [int]$Matches[1] } else { 0 } } | Select-Object -Last 1
    if (-not $apkFile) { Stop-Build 'No dist\qth_dashboard-v*.apk: run scripts\release.ps1 first.' }
}

# -- Android SDK tools (aapt2: version + minSdk; apksigner: signing certificate)
$sdk = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } elseif ($env:ANDROID_SDK_ROOT) { $env:ANDROID_SDK_ROOT } else { Join-Path $env:LOCALAPPDATA 'Android\Sdk' }
$bt = Get-ChildItem (Join-Path $sdk 'build-tools') -Directory -ErrorAction SilentlyContinue |
    Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } | Select-Object -Last 1
if (-not $bt) { Stop-Build "Android build-tools not found under $sdk (set ANDROID_HOME)." }
$aapt2 = Join-Path $bt.FullName 'aapt2.exe'
$apksigner = Join-Path $bt.FullName 'apksigner.bat'
if (-not $env:JAVA_HOME) {
    $jbr = 'C:\Program Files\Android\Android Studio\jbr'
    if (Test-Path $jbr) { $env:JAVA_HOME = $jbr }
}

$badging = (& $aapt2 dump badging $apkFile.FullName 2>$null) -join "`n"
if ($badging -notmatch "versionCode='(\d+)' versionName='([^']+)'") { Stop-Build "aapt2 could not read $($apkFile.Name)." }
$versionCode = [int]$Matches[1]; $versionName = $Matches[2]
$minSdk = if ($badging -match "minSdkVersion:'(\d+)'") { [int]$Matches[1] } else { 0 }
$version = "$versionName+$versionCode"

$certs = (& cmd /c "`"$apksigner`" verify --print-certs `"$($apkFile.FullName)`" 2>nul") -join "`n"
if ($certs -notmatch 'certificate SHA-256 digest: ([0-9a-f]{64})') { Stop-Build "apksigner could not verify $($apkFile.Name)." }
$cert = $Matches[1]
$debugSigned = $certs -match 'CN=Android Debug'
if ($debugSigned) {
    Write-Warning ("$($apkFile.Name) is signed with the DEBUG key. Fine for your own phone, but don't publish it: " +
        'phones only update an app signed with the same key, so switching to a real key later forces everyone ' +
        'to uninstall first. Create the release key once (docs/android-distribution.md), then release again. ' +
        'deploy\upload.ps1 -Android refuses this bundle unless you pass -AllowDebugSigned.')
}

# Android version names for minSdk (shown on the page).
$androidName = @{ 21 = '5.0'; 22 = '5.1'; 23 = '6'; 24 = '7.0'; 25 = '7.1'; 26 = '8.0'; 27 = '8.1'; 28 = '9'; 29 = '10';
    30 = '11'; 31 = '12'; 32 = '12L'; 33 = '13'; 34 = '14'; 35 = '15'; 36 = '16' }
$minAndroid = if ($androidName.ContainsKey($minSdk)) { "Android $($androidName[$minSdk])" } else { "Android API $minSdk" }

# -- Facts ---------------------------------------------------------------------
$sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $apkFile.FullName).Hash.ToLowerInvariant()
$bytes = $apkFile.Length
$built = (Get-Date).ToUniversalTime()
$released = $apkFile.LastWriteTimeUtc.ToString('yyyy-MM-dd')
$apkName = "qth-dashboard-$version.apk"

function Get-Git([string[]]$a) {
    try { $o = & git -C $repo @a 2>$null; if ($LASTEXITCODE -eq 0) { return $o } } catch { }
    return $null
}
$commit = Get-Git @('rev-parse', '--short=12', 'HEAD'); if (-not $commit) { $commit = 'unknown' }
# What's new: the last release commits' "(...)" summaries - scripts\release.ps1
# commits are "Release X.Y.Z+N (summary)".
$changes = @()
foreach ($l in @(Get-Git @('log', '--format=%s', '-n', '400'))) {
    if ($l -match '^Release (\S+) \((.+)\)\s*$') { $changes += , @($Matches[1], $Matches[2]) }
    if ($changes.Count -ge 6) { break }
}
if ($changes.Count -eq 0) { $changes = , @($version, 'Bug fixes and improvements.') }

function ConvertTo-Html([string]$s) { [Net.WebUtility]::HtmlEncode($s) }
$changeHtml = ($changes | ForEach-Object { "    <li><b>$(ConvertTo-Html $_[0])</b> $([char]0x2014) $(ConvertTo-Html $_[1])</li>" }) -join "`n"

$page = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'android\index.html'))
$fill = [ordered]@{
    '{{APK_FILE}}' = ConvertTo-Html $apkName; '{{VERSION}}' = ConvertTo-Html $version
    '{{SIZE_MB}}' = ('{0:N0}' -f ($bytes / 1MB)); '{{DATE}}' = $released
    '{{MIN_ANDROID}}' = ConvertTo-Html $minAndroid; '{{SHA256}}' = $sha; '{{CERT_SHA256}}' = $cert
    '{{CHANGES}}' = $changeHtml
}
foreach ($k in $fill.Keys) { $page = $page.Replace($k, $fill[$k]) }
if ($page -match '\{\{[A-Z_0-9]+\}\}') { Stop-Build "deploy/android/index.html has an unknown placeholder $($Matches[0])." }

$latest = [ordered]@{
    format = 1; app = 'com.elgassia.qthdashboard'; version = $version; version_name = $versionName
    version_code = $versionCode; file = $apkName; bytes = $bytes; sha256 = $sha; min_sdk = $minSdk
    cert_sha256 = $cert; released = $released
    changes = @($changes | ForEach-Object { [ordered]@{ version = $_[0]; summary = $_[1] } })
}
$bundle = [ordered]@{
    kind = 'qth-android'; format = 1; built_utc = $built.ToString('yyyy-MM-ddTHH:mm:ssZ'); commit = $commit
    source_apk = $apkFile.Name; debug_signed = [bool]$debugSigned
    version = $version; version_code = $versionCode; file = $apkName; bytes = $bytes; sha256 = $sha
    index_sha256 = ''; latest_sha256 = ''
}

# -- Write the bundle ------------------------------------------------------------
$name = 'android-' + $built.ToString('yyyyMMdd-HHmmss')
$dir = Join-Path $out $name
if (Test-Path $dir) { Stop-Build "$dir already exists (two builds in the same second?): run again." }
$part = "$dir.part"
if (Test-Path $part) { Remove-Item -Recurse -Force $part }
New-Item -ItemType Directory -Path $part | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)
try {
    Copy-Item -LiteralPath $apkFile.FullName -Destination (Join-Path $part $apkName)
    [IO.File]::WriteAllText((Join-Path $part 'index.html'), $page.Replace("`r`n", "`n"), $utf8)
    [IO.File]::WriteAllText((Join-Path $part 'latest.json'), (($latest | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    $bundle.index_sha256 = (Get-FileHash -Algorithm SHA256 (Join-Path $part 'index.html')).Hash.ToLowerInvariant()
    $bundle.latest_sha256 = (Get-FileHash -Algorithm SHA256 (Join-Path $part 'latest.json')).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText((Join-Path $part 'bundle.json'), (($bundle | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    Move-Item $part $dir
} catch {
    Remove-Item -Recurse -Force $part -ErrorAction SilentlyContinue
    throw
}
[IO.File]::WriteAllText((Join-Path $out 'LATEST_ANDROID'), "$name`n", $utf8)

# Keep the newest -KeepBundles Android bundles.
Get-ChildItem $out -Directory -Filter 'android-*' | Where-Object { $_.Name -notlike '*.part' } |
    Sort-Object Name -Descending | Select-Object -Skip $KeepBundles | ForEach-Object { Remove-Item -Recurse -Force $_.FullName }

$signed = if ($debugSigned) { 'DEBUG key (not for publishing)' } else { "release key $($cert.Substring(0, 16))..." }
Write-Host "Android bundle: $dir"
Write-Host ("  version {0}, {1:N1} MB, {2}+, signed with {3}" -f $version, ($bytes / 1MB), $minAndroid, $signed)
Write-Host 'Upload it when you are ready:  .\deploy\upload.ps1 -HostName USER@HOST -Android'
exit 0

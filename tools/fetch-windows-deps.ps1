# Downloads and verifies the pinned third-party binaries CaptionCentre's Windows
# build links against or ships, into vendor-cache/ (git-ignored).
#
#   powershell -ExecutionPolicy Bypass -File tools\fetch-windows-deps.ps1
#
# Every file is checked against a pinned SHA-256 before it is extracted, and
# every DLL that ships must carry a valid Microsoft Authenticode signature.
#
# It also installs the release ffmpeg sidecar: an LGPL static build from
# FFmpeg-Builds (github.com/FFmpeg-Builds/FFmpeg-Builds, formerly
# BtbN/FFmpeg-Builds), copied to AutoSubs-App/src-tauri/binaries/ (git-ignored).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# Windows' bsdtar reads zip/nupkg; a Git-for-Windows GNU tar earlier on PATH can't.
$tar = Join-Path $env:SystemRoot 'System32\tar.exe'
$repoRoot = Split-Path $PSScriptRoot -Parent
$root = Join-Path $repoRoot 'vendor-cache'
New-Item -ItemType Directory -Force $root | Out-Null

$packages = @(
    @{ Id = 'microsoft.ml.onnxruntime.directml'; Version = '1.24.4'
       Sha256 = '57E9F11B73437BEF7A309496135D4C1F96B1A8E9DDBA60013FA27BFC1D788681' },
    @{ Id = 'microsoft.ai.directml'; Version = '1.15.4'
       Sha256 = '4E7CB7DDCE8CF837A7A75DC029209B520CA0101470FCDF275C1F49736A3615B9' }
)

foreach ($p in $packages) {
    $name = "$($p.Id).$($p.Version)"
    $file = Join-Path $root "$name.nupkg"
    if (-not (Test-Path $file)) {
        Write-Host "Downloading $name from nuget.org"
        Invoke-WebRequest "https://api.nuget.org/v3-flatcontainer/$($p.Id)/$($p.Version)/$name.nupkg" -OutFile $file -UseBasicParsing
    }
    $hash = (Get-FileHash $file -Algorithm SHA256).Hash
    if ($hash -ne $p.Sha256) {
        Remove-Item $file
        throw "$name checksum mismatch: got $hash, expected $($p.Sha256)"
    }
    $dest = Join-Path $root $name
    if (-not (Test-Path $dest)) {
        New-Item -ItemType Directory -Force $dest | Out-Null
        & $tar -xf $file -C $dest
        if ($LASTEXITCODE -ne 0) { throw "could not extract $name" }
    }
    Write-Host "OK  $name"
}

$shipped = @(
    'microsoft.ml.onnxruntime.directml.1.24.4\runtimes\win-x64\native\onnxruntime.dll',
    'microsoft.ml.onnxruntime.directml.1.24.4\runtimes\win-x64\native\onnxruntime_providers_shared.dll',
    'microsoft.ai.directml.1.15.4\bin\x64-win\DirectML.dll'
)
foreach ($rel in $shipped) {
    $path = Join-Path $root $rel
    $sig = Get-AuthenticodeSignature $path
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "$rel is not validly signed by Microsoft ($($sig.Status))"
    }
    Write-Host "OK  signed by Microsoft: $rel"
}

# --- Visual C++ runtime (app-local) ------------------------------------------
# onnxruntime.dll needs msvcp140, msvcp140_1, vcruntime140 and vcruntime140_1,
# and CaptionCentre.exe needs msvcp140 (whisper.cpp is built with /MD). A clean
# Windows install does not always have the VC++ 2015-2022 redistributable, so
# the installer ships these Microsoft-signed files next to the exe (app-local
# deployment, allowed for the Visual Studio "Redistributable Code"). They come
# from the newest Visual Studio redist folder on the build machine.
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { throw 'vswhere.exe not found: Visual Studio (C++ workload) is required' }
$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$crtDir = Get-ChildItem (Join-Path $vsPath 'VC\Redist\MSVC\*\x64\Microsoft.VC14*.CRT') -Directory |
    Sort-Object { [version]($_.Parent.Parent.Name) } -Descending | Select-Object -First 1
if (-not $crtDir) { throw "no VC++ redist folder under $vsPath\VC\Redist\MSVC" }
$vcDest = Join-Path $root 'vc-runtime'
New-Item -ItemType Directory -Force $vcDest | Out-Null
foreach ($dll in 'msvcp140.dll', 'msvcp140_1.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
    $src = Join-Path $crtDir.FullName $dll
    $sig = Get-AuthenticodeSignature $src
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "$src is not validly signed by Microsoft ($($sig.Status))"
    }
    Copy-Item $src (Join-Path $vcDest $dll) -Force
}
Write-Host "OK  VC++ runtime $($crtDir.Parent.Parent.Name) -> vendor-cache\vc-runtime"

# --- ffmpeg (LGPL-2.1-or-later, static) --------------------------------------
# A dated FFmpeg-Builds release of the 8.1 stable branch. Upstream prunes old
# autobuild releases after a few weeks: once vendor-cache holds the verified
# zip it is reused, and refreshing means picking a newer autobuild tag and
# updating all three values below (the hash is in that release's
# checksums.sha256 and on the GitHub release page).
$ffmpeg = @{
    Tag    = 'autobuild-2026-11-23-12-43'
    Zip    = 'ffmpeg-n8.1.3-39-g660b5aa7db-win64-lgpl-8.1.zip'
    Sha256 = 'F0CA6F38361A853BAAA010DF76E62444E862437C29FBF09B13B008040641D10C'
}
$ffBase = "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/$($ffmpeg.Tag)"
$ffZip = Join-Path $root $ffmpeg.Zip
if (-not (Test-Path $ffZip)) {
    Write-Host "Downloading $($ffmpeg.Zip) from FFmpeg-Builds $($ffmpeg.Tag)"
    Invoke-WebRequest "$ffBase/$($ffmpeg.Zip)" -OutFile $ffZip -UseBasicParsing
}
$hash = (Get-FileHash $ffZip -Algorithm SHA256).Hash
if ($hash -ne $ffmpeg.Sha256) {
    Remove-Item $ffZip
    throw "$($ffmpeg.Zip) checksum mismatch: got $hash, expected $($ffmpeg.Sha256)"
}
# Cross-check against the checksums file the release publishes.
$sums = Join-Path $root "ffmpeg-$($ffmpeg.Tag).checksums.sha256"
if (-not (Test-Path $sums)) {
    Invoke-WebRequest "$ffBase/checksums.sha256" -OutFile $sums -UseBasicParsing
}
$pattern = '^([0-9a-fA-F]{64})\s+\*?' + [regex]::Escape($ffmpeg.Zip) + '$'
$published = Get-Content $sums | ForEach-Object { if ($_ -match $pattern) { $Matches[1].ToUpper() } }
if ($published -ne $ffmpeg.Sha256) {
    throw "$($ffmpeg.Zip) is not listed with the pinned hash in the release's checksums.sha256"
}
Write-Host "OK  $($ffmpeg.Zip)"

$ffName = [IO.Path]::GetFileNameWithoutExtension($ffmpeg.Zip)
$ffExe = Join-Path $root "$ffName\bin\ffmpeg.exe"
if (-not (Test-Path $ffExe)) {
    & $tar -xf $ffZip -C $root "$ffName/bin/ffmpeg.exe" "$ffName/LICENSE.txt"
    if ($LASTEXITCODE -ne 0) { throw "could not extract ffmpeg.exe from $($ffmpeg.Zip)" }
}
$version = (& $ffExe -hide_banner -version | Select-Object -First 1)
if ($version -notmatch '^ffmpeg version n8\.1\.') { throw "unexpected ffmpeg build: $version" }
$config = (& $ffExe -hide_banner -buildconf) -join ' '
if ($config -match '--enable-gpl|--enable-nonfree') { throw 'ffmpeg build is not LGPL' }

$binDir = Join-Path $repoRoot 'AutoSubs-App\src-tauri\binaries'
New-Item -ItemType Directory -Force $binDir | Out-Null
Copy-Item $ffExe (Join-Path $binDir 'ffmpeg-x86_64-pc-windows-msvc.exe') -Force
Write-Host "OK  $version (LGPL) -> AutoSubs-App\src-tauri\binaries\ffmpeg-x86_64-pc-windows-msvc.exe"

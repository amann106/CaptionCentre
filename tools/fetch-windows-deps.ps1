# Downloads and verifies the pinned third-party binaries CaptionCentre's Windows
# build links against or ships, into vendor-cache/ (git-ignored).
#
#   powershell -ExecutionPolicy Bypass -File tools\fetch-windows-deps.ps1
#
# Every file is checked against a pinned SHA-256 before it is extracted, and
# every DLL that ships must carry a valid Microsoft Authenticode signature.
$ErrorActionPreference = 'Stop'
$root = Join-Path (Split-Path $PSScriptRoot -Parent) 'vendor-cache'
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
        tar -xf $file -C $dest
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

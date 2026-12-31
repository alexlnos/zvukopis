param([string]$Destination = 'C:\dev\tools')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$url = 'https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/autobuild-2026-12-26-12-40/ffmpeg-n9.1-63-g97bfcd7fe3-win64-lgpl-9.1.zip'
$expected = '5471cdb5dbea28d0ad0fe7b6384218aad3b0b1033ec905102bcb3f4b30ab0d81'
$staging = Join-Path $env:TEMP ([guid]::NewGuid().ToString())
New-Item -ItemType Directory $staging | Out-Null
$archive = "$staging\ffmpeg.zip"
try {
    Invoke-WebRequest -UseBasicParsing $url -OutFile $archive
    $actual = (Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        throw "FFmpeg SHA-256 mismatch: $actual"
    }
    New-Item -ItemType Directory -Force $destination | Out-Null
    $unpacked = "$staging\unpacked"
    Expand-Archive $archive $unpacked -Force
    foreach ($tool in 'ffmpeg.exe', 'ffprobe.exe') {
        $binary = Get-ChildItem $unpacked -Filter $tool -Recurse -File |
            Where-Object { $_.Directory.Name -eq 'bin' } |
            Select-Object -First 1
        if (-not $binary) { throw "$tool was not found in the verified FFmpeg archive" }
        Copy-Item $binary.FullName $destination -Force
    }
    Write-Output 'FFmpeg 9.1 installed and verified'
} finally {
    Remove-Item -LiteralPath $staging -Recurse -Force
}

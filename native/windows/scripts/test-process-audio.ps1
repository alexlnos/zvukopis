param([string]$FFmpeg = 'C:\dev\tools\ffmpeg.exe')

# Run inside the Windows 11 QEMU guest from start-dev-vm.sh.
# No window, monitor, endpoint loopback or microphone is ever recorded.
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    Write-Output 'SKIP Windows 11 QEMU guest required.'
    exit 77
}
$dotnet = (Get-Command dotnet.exe -CommandType Application).Source
$tools = Join-Path $PSScriptRoot 'ProcessAudioTest'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('Zvukopis-ProcessAudio-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($temp)
try {
    # Keep all generated .cs, bin and obj files out of the main WinUI compile glob.
    Copy-Item -LiteralPath (Join-Path $tools 'ProcessAudioTest.csproj') -Destination $temp
    Copy-Item -LiteralPath (Join-Path $tools 'Program.cs.txt') -Destination (Join-Path $temp 'Program.cs')
    $out = Join-Path $temp 'out'
    & $dotnet build (Join-Path $temp 'ProcessAudioTest.csproj') -c Release -p:Platform=x64 --nologo -v:q -o $out
    if ($LASTEXITCODE -ne 0) { throw 'Offline build failed. Use the SDK and NuGet cache of the WinUI build.' }
    & $dotnet (Join-Path $out 'ProcessAudioTest.dll') $FFmpeg
    $status = $LASTEXITCODE
    if ($status -ne 0 -and $status -ne 77) { throw "Process isolation failed with exit code $status." }
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}
exit $status

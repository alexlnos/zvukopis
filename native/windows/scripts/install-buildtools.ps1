$ErrorActionPreference = 'Stop'
$installer = "$env:TEMP\vs_buildtools.exe"
if (-not (Test-Path $installer)) {
    Invoke-WebRequest 'https://aka.ms/vs/17/release/vs_buildtools.exe' -OutFile $installer
}
$arguments = @(
    '--quiet',
    '--wait',
    '--norestart',
    '--add', 'Microsoft.VisualStudio.Workload.VCTools',
    '--includeRecommended'
)
$process = Start-Process -FilePath $installer -ArgumentList $arguments -Wait -PassThru
Write-Output "Build Tools exit code: $($process.ExitCode)"
exit $process.ExitCode

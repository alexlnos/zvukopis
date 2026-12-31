param(
    [string]$Library = 'C:\dev\demo',
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'
$env:DOTNET_ROOT = 'C:\dotnet'
$env:PATH = 'C:\dev\tools;' + $env:PATH
$env:ZVUKOPIS_TRACE = 'C:\dev\app-start.log'
Remove-Item $env:ZVUKOPIS_TRACE -ErrorAction SilentlyContinue
$env:ZVUKOPIS_LIBRARY = $Library
$env:ZVUKOPIS_RESOURCES = 'C:\dev\Resources'
$executable = 'C:\dev\native\windows\bin\x64\Release\net10.0-windows10.0.19041.0\Zvukopis.exe'
if (-not (Test-Path $executable)) { throw "Executable was not found: $executable" }
Copy-Item 'C:\dev\core\target\release\zvuk_ffi.dll' (Split-Path $executable) -Force
if ($NoWait) {
    Start-Process $executable
    Write-Output 'Application started'
    return
}
try {
    & $executable
    Write-Output "Application exit code: $LASTEXITCODE"
}
catch {
    Write-Output ($_ | Out-String)
    exit 1
}

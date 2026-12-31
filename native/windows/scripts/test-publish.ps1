param([Parameter(Mandatory=$true)][string]$Publish)
# Run on an interactive test desktop. Never open the current user's library.
$ErrorActionPreference = 'Stop'
$base = (Resolve-Path $Publish).Path
$test = Join-Path $env:TEMP ("ZvukopisSmoke-" + [guid]::NewGuid())
$original = @{}
foreach ($name in 'PATH','DOTNET_ROOT','ZVUKOPIS_LIBRARY','ZVUKOPIS_TRACE','ZVUKOPIS_NO_NETWORK','ZVUKOPIS_RESOURCES','ZVUKOPIS_EXIT_ON_CLOSE') {
    $original[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$app = $null
try {
    New-Item -ItemType Directory $test | Out-Null
    $env:DOTNET_ROOT = $null
    $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
    $env:ZVUKOPIS_LIBRARY = "$test\Library"
    $env:ZVUKOPIS_TRACE = "$test\stages.txt"
    $env:ZVUKOPIS_NO_NETWORK = '1'
    $env:ZVUKOPIS_EXIT_ON_CLOSE = '1'
    $env:ZVUKOPIS_RESOURCES = $null
    $app = Start-Process "$base\Zvukopis.exe" -WorkingDirectory $test -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    do {
        Start-Sleep -Milliseconds 500
        $app.Refresh()
        if ($app.HasExited) { throw 'The packaged app exited before activation.' }
        $activated = (Test-Path $env:ZVUKOPIS_TRACE) -and (Select-String -Quiet -SimpleMatch 'window-activated' -Path $env:ZVUKOPIS_TRACE)
    } while ((!$activated -or !$app.MainWindowHandle) -and [DateTime]::UtcNow -lt $deadline)
    if (!$activated -or !$app.MainWindowHandle) { throw 'Window did not activate in 90 seconds.' }
    if (!(Test-Path "$test\Library\Models")) { throw 'The isolated store did not open.' }
    if (!$app.CloseMainWindow() -or !$app.WaitForExit(30000) -or $app.ExitCode -ne 0) {
        throw 'The window did not close normally.'
    }
    Write-Output 'OK packaged launch, isolated library, normal exit'
} finally {
    foreach ($name in $original.Keys) {
        [Environment]::SetEnvironmentVariable($name, $original[$name], 'Process')
    }
    if ((!$app -or $app.HasExited) -and (Test-Path $test)) {
        Remove-Item -LiteralPath $test -Recurse -Force
    }
}

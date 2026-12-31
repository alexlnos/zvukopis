param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][string]$SHA256,
    [string]$FailedInstaller,
    [string]$FailedSHA256,
    [switch]$IsolatedVM
)
# Run as a separate process from test-installer.ps1 in an empty account.
# The initial install, replacement and final cleanup belong to that script.
$ErrorActionPreference = 'Stop'
$install = Join-Path $env:LOCALAPPDATA 'Programs\Zvukopis'
$actual = Join-Path $env:LOCALAPPDATA 'Zvukopis'
$registration = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Zvukopis'
$payload = (Resolve-Path -LiteralPath $Installer).Path
if (!$IsolatedVM -or $env:ZV_UPDATE_QA -notmatch '^[a-f0-9-]{36}$' -or
    !(Test-Path -LiteralPath "$actual\$($env:ZV_UPDATE_QA).test" -PathType Leaf) -or
    (Get-Process Zvukopis -ErrorAction SilentlyContinue) -or
    !(Test-Path -LiteralPath "$install\app\.zvukopis" -PathType Leaf) -or
    $SHA256 -notmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $payload).Hash -ne $SHA256) {
    throw 'This test must run under test-installer.ps1 in a dedicated account with a verified installer.'
}
$dir = Join-Path $env:TEMP ('ZvukopisUpdate-' + [guid]::NewGuid())
New-Item -ItemType Directory $dir | Out-Null
$env:ZVUKOPIS_NO_NETWORK = '1'
$env:ZVUKOPIS_EXIT_ON_CLOSE = '1'
$env:ZVUKOPIS_RESOURCES = $null
$env:ZVUKOPIS_LIBRARY = Join-Path $dir 'Library'
$env:DOTNET_ROOT = $null
$library = $env:ZVUKOPIS_LIBRARY
New-Item -ItemType Directory -Path "$library\Models" | Out-Null
[IO.File]::WriteAllText("$library\Library.json", '{"initialized":true,"projects":[],"recordings":[]}')
[IO.File]::WriteAllText("$library\Desktop.json", '{"updates":false,"english":true,"usage":false,"diagnostics":false}')
[IO.File]::WriteAllText("$library\Models\stand-in", 'keep')
$files = @("$library\Library.json", "$library\Desktop.json", "$library\Models\stand-in")
$initial = (Get-FileHash -LiteralPath $files).Hash -join ' '
function Assert-Data {
    if (((Get-FileHash -LiteralPath $files).Hash -join ' ') -ne $initial) {
        throw 'The upgrade changed the test library, settings or model.'
    }
}
function Invoke-Handoff([string]$package, [string]$stage, [bool]$expectFailure) {
    $env:ZVUKOPIS_TRACE = Join-Path $dir ($stage + '.log')
    # A separate, cooperative PowerShell process supplies a real parent handle.
    # Do not close or stop an existing GUI session to simulate its exit.
    $name = 'Local\Zvukopis-qa-' + [guid]::NewGuid()
    $exitGate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $name)
    $client = Start-Process powershell.exe -ArgumentList @('-NoProfile','-NonInteractive','-Command',
        "[Threading.EventWaitHandle]::OpenExisting('$name').WaitOne(120000)") -WindowStyle Hidden -PassThru
    $prefix = 'Local\ru.zvukopis.windows.'
    $ready = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $prefix + 'setup.' + $client.Id)
    $commit = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $prefix + 'commit.' + $client.Id)
    try {
        $setup = Start-Process -FilePath $package -ArgumentList @('/S', "/ZVUPDATE=$($client.Id)") -WorkingDirectory $install -PassThru
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (!$ready.WaitOne(100)) {
            if ($setup.HasExited -or $clock.Elapsed.TotalSeconds -gt 60) { throw 'No Setup handoff.' }
        }
        if ($client.HasExited -or $setup.HasExited) { throw 'Setup did not wait for consent.' }
        [void]$commit.Set()
        if ($setup.WaitForExit(350)) { throw 'Setup did not wait for the parent to exit.' }
        [void]$exitGate.Set()
        if (!$client.WaitForExit(15000)) { throw 'Client failed to exit normally.' }
        if (!$setup.WaitForExit(180000) -or ($setup.ExitCode -ne 0) -ne $expectFailure) {
            throw "Unexpected installer status during $stage."
        }
    } finally {
        [void]$exitGate.Set()
        $exitGate.Dispose()
        $ready.Dispose()
        $commit.Dispose()
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 300
        $running = @(Get-Process Zvukopis -ErrorAction SilentlyContinue)
        $loaded = (Test-Path $env:ZVUKOPIS_TRACE) -and
            (Select-String -Quiet -SimpleMatch $stage -Path $env:ZVUKOPIS_TRACE)
        if ($clock.Elapsed.TotalSeconds -gt 90) { throw "The app did not reach $stage." }
    } while (!$loaded -or $running.Count -ne 1 -or !$running[0].MainWindowHandle)
    $window = $running[0]
    if ($window.Path -ne "$install\app\Zvukopis.exe") { throw 'Launched an unexpected executable.' }
    # Get-Process attaches by PID. Hold a handle before asking the app to exit
    # so Windows PowerShell can still query the exit code after the PID is gone.
    [void]$window.Handle
    if (!$window.CloseMainWindow()) { throw "$stage rejected the close request." }
    if (!$window.WaitForExit(30000)) { throw "$stage did not exit in 30 seconds." }
    if ($null -eq $window.ExitCode) { throw "$stage exit code unavailable." }
    if ($window.ExitCode -ne 0) { throw "$stage exit code $($window.ExitCode)." }
    Assert-Data
}

try {
    # No ready/commit gates for this PID. Setup must reject the attempt.
    $denied = Start-Process -FilePath $payload -ArgumentList @('/S', "/ZVUPDATE=$PID") -PassThru
    if (!$denied.WaitForExit(30000) -or !$denied.ExitCode -or (Get-Process Zvukopis -ErrorAction SilentlyContinue)) {
        throw 'Setup continued without a handoff.'
    }
    Invoke-Handoff $payload 'update-ready' $false
    $expected = (Get-FileHash -LiteralPath "$install\app\Zvukopis.dll").Hash
    $version = (Get-ItemProperty -Path $registration).DisplayVersion
    Write-Output "OK automatic install, restart, WinUI receipt and exit. Active DLL $expected"

    # The small throwaway installer exits before creating a window.
    # It adds no test switches to the shipping setup.
    if ($FailedInstaller) {
        $failed = (Resolve-Path -LiteralPath $FailedInstaller).Path
        if ($FailedSHA256 -notmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $failed).Hash -ne $FailedSHA256) {
            throw 'The prebuilt startup failure fixture does not match its checksum.'
        }
    } else {
        $broken = Join-Path $dir 'broken'
        New-Item -ItemType Directory -Path $broken | Out-Null
        & makensis /V2 "/DARTIFACT=$broken\Zvukopis.exe" "$PSScriptRoot\..\installer\test-early-exit.nsi"
        if ($LASTEXITCODE) { throw 'Could not build early-exit stub.' }
        foreach ($name in 'Zvukopis.dll','zvuk-worker.exe','zvuk_ffi.dll','ffmpeg.exe','ffprobe.exe','coreclr.dll') {
            [IO.File]::WriteAllText("$broken\$name", 'test only')
        }
        $failed = Join-Path $dir 'startup-failure.exe'
        & makensis /V2 '/DVERSION=99.1.2' "/DPAYLOAD=$broken" "/DARTIFACT=$failed" "$PSScriptRoot\..\installer\setup.nsi"
        if ($LASTEXITCODE -or !(Test-Path -LiteralPath $failed)) { throw 'Could not build faulty test candidate.' }
    }
    Invoke-Handoff $failed 'update-rollback' $true
    if ((Get-FileHash -LiteralPath "$install\app\Zvukopis.dll").Hash -ne $expected -or
        (Get-ItemProperty -Path $registration).DisplayVersion -ne $version -or
        [IO.File]::ReadAllText("$install\staging\Zvukopis.dll") -ne 'test only' -or
        [IO.File]::ReadAllText("$install\staging\.zvukopis") -ne '99.1.2') {
        throw 'Rollback did not restore the prior build or its registration.'
    }
    Write-Output "OK early process exit, automatic rollback, verified launch and unchanged library, settings and model"
} finally {
    if (!(Get-Process Zvukopis -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}

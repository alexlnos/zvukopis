param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][string]$SHA256,
    [switch]$IsolatedVM,
    [switch]$CheckUpdate,
    [switch]$CheckCleanDesktop,
    [string]$FailedInstaller,
    [string]$FailedSHA256,
    [string]$PreviousInstaller,
    [string]$PreviousSHA256
)
# Use only in an empty, dedicated Windows test account with an interactive desktop.
$ErrorActionPreference = 'Stop'
$app = Join-Path $env:LOCALAPPDATA 'Programs\Zvukopis'
$library = Join-Path $env:LOCALAPPDATA 'Zvukopis'
$uninstall = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Zvukopis'
if (!$IsolatedVM -or (Test-Path $app) -or (Test-Path $library) -or (Test-Path $uninstall) -or
    (Get-Process Zvukopis -ErrorAction SilentlyContinue)) {
    throw 'An isolated account without an existing install or library is required.'
}
# The installer must not add a sign-in launch without a user action.
function Assert-NoAutomaticStart {
    foreach ($key in 'Run','RunOnce') {
        $entry = "HKCU:\Software\Microsoft\Windows\CurrentVersion\$key"
        if ((Test-Path $entry) -and (Get-Item $entry).GetValue('Zvukopis')) {
            throw 'Found a Zvukopis login entry in the disposable user profile.'
        }
    }
    $folder = [Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)
    if ($folder -and (Test-Path $folder) -and (Get-ChildItem -LiteralPath $folder -Filter '*Zvukopis*')) {
        throw 'Found a Zvukopis login shortcut in the disposable user profile.'
    }
}
Assert-NoAutomaticStart
$withPrevious = $PSBoundParameters.ContainsKey('PreviousInstaller')
if ($CheckCleanDesktop) {
    $tools = @(Get-Command 'dotnet.exe','devenv.exe','cargo.exe','rustc.exe','cl.exe','msbuild.exe','ffmpeg.exe' -ErrorAction SilentlyContinue)
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    foreach ($root in $roots) {
        foreach ($sub in 'Microsoft Visual Studio\Installer\vswhere.exe','dotnet\dotnet.exe','Windows Kits\10\bin') {
            if (Test-Path (Join-Path $root $sub)) { throw 'This test requires Windows without a developer toolchain.' }
        }
    }
    if ($tools.Count -or (Test-Path 'C:\dev\tools') -or (Test-Path 'C:\dotnet\dotnet.exe')) {
        throw 'This test requires a clean Windows desktop.'
    }
    Write-Output "OK clean Windows $([Environment]::OSVersion.Version), no SDK, external FFmpeg or development tools"
}
if ($withPrevious -ne $PSBoundParameters.ContainsKey('PreviousSHA256')) {
    throw 'Supply both PreviousInstaller and PreviousSHA256.'
}
function Resolve-VerifiedInstaller([string]$path, [string]$digest) {
    $file = (Resolve-Path -LiteralPath $path).Path
    if ($digest -notmatch '^[a-f0-9]{64}$' -or (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash -ne $digest) {
        throw "Wrong installer checksum for $file."
    }
    return $file
}
# Verify all packages before making any changes to the test account.
$installerPath = Resolve-VerifiedInstaller $Installer $SHA256
$failureArguments = @()
if ($PSBoundParameters.ContainsKey('FailedInstaller') -or $PSBoundParameters.ContainsKey('FailedSHA256')) {
    if (!$CheckUpdate -or !$FailedInstaller -or !$FailedSHA256) {
        throw 'Provide -CheckUpdate, -FailedInstaller and -FailedSHA256 together.'
    }
    $failedPath = Resolve-VerifiedInstaller $FailedInstaller $FailedSHA256
    if ($FailedSHA256 -eq $SHA256 -or $FailedSHA256 -eq $PreviousSHA256) {
        throw 'The startup failure fixture must not be a working build.'
    }
    $failureArguments = @('-FailedInstaller', $failedPath, '-FailedSHA256', $FailedSHA256)
} elseif ($CheckUpdate -and !(Get-Command makensis -ErrorAction SilentlyContinue)) {
    throw 'Use makensis on PATH or provide a verified startup failure fixture.'
}
$firstPath = $installerPath
if ($withPrevious) {
    $firstPath = Resolve-VerifiedInstaller $PreviousInstaller $PreviousSHA256
    if ($SHA256 -eq $PreviousSHA256) { throw 'Rollback requires two different packages.' }
}
function Invoke-Setup([string]$path) {
    $proc = Start-Process -FilePath $path -ArgumentList '/S' -PassThru -Wait
    if ($proc.ExitCode -ne 0) { throw 'Setup failed.' }
}
function Get-BuildDigest([string]$folder) {
    $dir = Get-Item -LiteralPath $folder -Force
    if (!$dir.PSIsContainer -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        !(Test-Path -LiteralPath "$folder\.zvukopis" -PathType Leaf) -or
        !(Test-Path -LiteralPath "$folder\Zvukopis.exe" -PathType Leaf)) {
        throw "Invalid installation directory $folder."
    }
    return (Get-FileHash -Algorithm SHA256 -LiteralPath "$folder\Zvukopis.dll").Hash
}
function Assert-Builds([string]$active, [string]$backup) {
    if ((Get-BuildDigest "$app\app") -ne $active -or (Get-BuildDigest "$app\previous") -ne $backup -or
        !(Test-Path $uninstall) -or (Get-FileHash -LiteralPath $marker).Hash -ne $markerDigest) {
        throw 'Unexpected active build, backup, registration or data marker.'
    }
}
function Switch-Builds([string]$active, [string]$backup) {
    Assert-Builds $active $backup
    if (Get-Process Zvukopis -ErrorAction SilentlyContinue) { throw 'Close the test app before rollback.' }
    # Exchange the two verified directories on the same volume. Never delete
    # either build. Undo completed moves if a subsequent rename fails.
    $temp = Join-Path $app ('swap-' + [guid]::NewGuid())
    [IO.Directory]::Move("$app\app", $temp)
    try {
        [IO.Directory]::Move("$app\previous", "$app\app")
        try { [IO.Directory]::Move($temp, "$app\previous") }
        catch {
            [IO.Directory]::Move("$app\app", "$app\previous")
            throw
        }
    } catch {
        [IO.Directory]::Move($temp, "$app\app")
        throw
    }
    Assert-Builds $backup $active
}
Invoke-Setup $firstPath
$firstDigest = Get-BuildDigest "$app\app"
if (!(Test-Path $uninstall)) {
    throw 'Installation did not register.'
}
& "$PSScriptRoot\test-publish.ps1" -Publish "$app\app"
New-Item -ItemType Directory -Path $library | Out-Null
$marker = Join-Path $library ([guid]::NewGuid().ToString() + '.test')
Set-Content -LiteralPath $marker -Value 'preserve'
$markerDigest = (Get-FileHash -LiteralPath $marker).Hash
try {
    Invoke-Setup $installerPath
    $currentDigest = Get-BuildDigest "$app\app"
    if ($withPrevious -and $firstDigest -eq $currentDigest) {
        throw 'The two packages must contain different program DLLs to demonstrate rollback.'
    }
    if (!$withPrevious -and $firstDigest -ne $currentDigest) {
        throw 'Reinstalling the same package changed the program DLL.'
    }
    Assert-Builds $currentDigest $firstDigest
    & "$PSScriptRoot\test-publish.ps1" -Publish "$app\app"
    if ($withPrevious) {
        Switch-Builds $currentDigest $firstDigest
        & "$PSScriptRoot\test-publish.ps1" -Publish "$app\app"
        Write-Output "OK rollback launch, active DLL $firstDigest"
        Switch-Builds $firstDigest $currentDigest
        & "$PSScriptRoot\test-publish.ps1" -Publish "$app\app"
        Write-Output "OK restored upgrade launch, active DLL $currentDigest"
    }
    Assert-Builds $currentDigest $firstDigest
    Assert-NoAutomaticStart
    if ($CheckCleanDesktop) {
        & "$PSScriptRoot\test-damaged-library.ps1" -Publish "$app\app"
        & "$PSScriptRoot\test-layout.ps1" -Publish "$app\app"
        Assert-Builds $currentDigest $firstDigest
    }
    if ($CheckUpdate) {
        if ($withPrevious) { Switch-Builds $currentDigest $firstDigest }
        $originalToken = $env:ZV_UPDATE_QA
        try {
            $env:ZV_UPDATE_QA = [IO.Path]::GetFileNameWithoutExtension($marker)
            $options = @('-IsolatedVM', '-Installer', $installerPath, '-SHA256', $SHA256) + $failureArguments
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot\test-update.ps1" @options
            if ($LASTEXITCODE -or (Get-BuildDigest "$app\app") -ne $currentDigest -or
                (Get-FileHash -LiteralPath $marker).Hash -ne $markerDigest) {
                throw 'Automatic update and startup rollback test failed.'
            }
        } finally {
            $env:ZV_UPDATE_QA = $originalToken
        }
    }
    Invoke-Setup "$app\Uninstall.exe"
    # NSIS may finish from a temporary copy after its first process exits.
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (((Test-Path "$app\Uninstall.exe") -or (Test-Path $uninstall)) -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 250
    }
    if ((Test-Path "$app\app") -or (Test-Path "$app\previous") -or (Test-Path "$app\staging") -or (Test-Path "$app\Uninstall.exe") -or
        (Test-Path $uninstall) -or (Get-FileHash -LiteralPath $marker).Hash -ne $markerDigest) {
        throw 'Uninstall check failed.'
    }
    Assert-NoAutomaticStart
    Write-Output 'OK no unsolicited sign-in launch'
    Write-Output 'OK install, replacement, launch, backup and data preservation after removal'
} finally {
    if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker }
    if ((Test-Path $library) -and !(Get-ChildItem -LiteralPath $library -Force)) { [IO.Directory]::Delete($library) }
}

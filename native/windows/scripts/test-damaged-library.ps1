param(
    [Parameter(Mandatory=$true)][string]$Publish,
    [ValidateRange(0,60)][int]$InspectSeconds = 0
)
# Exercise startup in a fresh disposable directory. No live profile is used.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$exe = Join-Path (Resolve-Path -LiteralPath $Publish).Path 'Zvukopis.exe'
$root = Join-Path $env:TEMP ("ZvukopisBroken-" + [guid]::NewGuid())
$library = Join-Path $root 'Library'
$index = Join-Path $library 'Library.json'
$trace = Join-Path $root 'events.txt'
$process = $null
try {
    $null = New-Item -ItemType Directory -Path $library -Force
    [IO.File]::WriteAllText($index, '{"recordings": [{"invalid":')
    [IO.File]::WriteAllText("$library\Desktop.json",'{"english":true,"usage":false,"diagnostics":false,"updates":false}')
    $before = (Get-FileHash $index).Hash
    $info = [System.Diagnostics.ProcessStartInfo]::new($exe)
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.EnvironmentVariables['ZVUKOPIS_LIBRARY'] = $library
    $info.EnvironmentVariables['ZVUKOPIS_TRACE'] = $trace
    $info.EnvironmentVariables['ZVUKOPIS_NO_NETWORK'] = '1'
    $info.EnvironmentVariables['ZVUKOPIS_EXIT_ON_CLOSE'] = '1'
    $info.EnvironmentVariables['PATH'] = "$env:SystemRoot\System32;$env:SystemRoot"
    $info.EnvironmentVariables.Remove('DOTNET_ROOT')
    $info.EnvironmentVariables.Remove('ZVUKOPIS_RESOURCES')
    $process = [Diagnostics.Process]::Start($info)
    $deadline = [DateTime]::UtcNow.AddSeconds(100)
    $buttons = @{}
    do {
        Start-Sleep -Milliseconds 400
        $process.Refresh()
        if ($process.HasExited) { throw 'Unexpected exit instead of recovery screen.' }
        if ($process.MainWindowHandle -eq [IntPtr]::Zero) { continue }
        $window = [Windows.Automation.AutomationElement]::FromHandle($process.MainWindowHandle)
        $visible = $window.FindAll([Windows.Automation.TreeScope]::Descendants,
                                    [Windows.Automation.Condition]::TrueCondition)
        $buttons = @{}
        $names = @()
        foreach ($item in $visible) {
            if ($item.Current.IsOffscreen) { continue }
            $names += $item.Current.Name
            if ($item.Current.ControlType -eq [Windows.Automation.ControlType]::Button) {
                $buttons[$item.Current.Name] = $item
            }
        }
        if ($buttons.ContainsKey('Open library folder') -and $buttons.ContainsKey('Quit')) { break }
    } while ([DateTime]::UtcNow -lt $deadline)
    if (!$buttons.ContainsKey('Quit') -or !$buttons.ContainsKey('Open library folder') -or
        !($names -contains 'Could not open the library') -or !(($names -join ' ').Contains($library)) -or
        !(($names -join ' ').Contains('Could not read the Library.json index')) -or
        $buttons.ContainsKey('Record') -or $buttons.ContainsKey('Import')) {
        throw 'Missing recovery actions or enabled write controls.'
    }
    if ($InspectSeconds) { Start-Sleep -Seconds $InspectSeconds }
    $buttons['Quit'].GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    if (!$process.WaitForExit(30000) -or $process.ExitCode -ne 0) { throw 'Recovery window failed to close.' }
    if ((Get-FileHash $index).Hash -ne $before -or !(Select-String 'library-open-error' -Path $trace -Quiet) -or
        (Select-String 'window-activated' -Path $trace -Quiet)) {
        throw 'The index changed or a recovery window reported success to the updater.'
    }
    Write-Output 'OK damaged library, explicit path, recovery controls, no activation acknowledgement, original bytes preserved'
} finally {
    if ($process -and !$process.HasExited) {
        [void]$process.CloseMainWindow()
        [void]$process.WaitForExit(20000)
    }
    if ((!$process -or $process.HasExited) -and (Test-Path -LiteralPath $root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}

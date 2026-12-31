param([Parameter(Mandatory=$true)][string]$Publish)
# Run in Windows PowerShell on an interactive desktop. UIA is scoped to the
# app started below. Never use the actual library, screen or audio devices.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
if (-not ('ZvukopisLayoutNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ZvukopisLayoutNative {
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", EntryPoint="SystemParametersInfoW")] private static extern bool Info(uint action, uint param, out Rect rect, uint flags);
    public static Rect GetWorkArea() {
        Rect area;
        if (!Info(0x0030, 0, out area, 0)) throw new InvalidOperationException("Cannot read monitor work area.");
        return area;
    }
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int height, uint flags);
}
'@
}
$assembly = Join-Path (Resolve-Path -LiteralPath $Publish).Path 'Zvukopis.exe'
if (!(Test-Path -LiteralPath $assembly -PathType Leaf)) { throw "Missing $assembly" }
$dir = Join-Path $env:TEMP ("ZvukopisLayout-" + [guid]::NewGuid())
$previous = @{}
foreach ($key in 'ZVUKOPIS_LIBRARY','ZVUKOPIS_TRACE','ZVUKOPIS_EXIT_ON_CLOSE','ZVUKOPIS_NO_NETWORK','ZVUKOPIS_RESOURCES') {
    $previous[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
}
$utf8 = New-Object Text.UTF8Encoding($false)
$process = $null
$window = $null
$priorDpi = [ZvukopisLayoutNative]::SetThreadDpiAwarenessContext([IntPtr](-4))
function Find-LayoutControl([string]$key, [int]$timeout=35) {
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, $key)
    $deadline = [DateTime]::UtcNow.AddSeconds($timeout)
    do {
        if ($process.HasExited) { throw "UI exited while finding $key." }
        $element = $window.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
        if ($element -and !$element.Current.IsOffscreen) { return $element }
        # A WinUI flyout can be represented by a separate popup HWND.
        if ($key -eq 'OpenEditor') {
            $owner = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
            $roots = [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $owner)
            foreach ($popup in $roots) {
                $item = $popup.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
                if ($item -and !$item.Current.IsOffscreen) { return $item }
            }
        }
        Start-Sleep -Milliseconds 150
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Not visible: $key."
}
function Invoke-LayoutControl([string]$key) {
    $element = Find-LayoutControl $key
    $element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Assert-LayoutGroup([string[]]$keys) {
    $bounds = $window.Current.BoundingRectangle
    $last = $null
    foreach ($key in $keys) {
        $element = Find-LayoutControl $key
        $box = $element.Current.BoundingRectangle
        if ($box.Width -lt 18 -or $box.Height -lt 18 -or
            $box.Left -lt $bounds.Left-2 -or $box.Top -lt $bounds.Top-2 -or
            $box.Right -gt $bounds.Right+2 -or $box.Bottom -gt $bounds.Bottom+2) {
            throw "$key clipped or empty: $box versus $bounds"
        }
        if ($last -and $box.Left+2 -lt $last.Right) { throw "$key overlaps previous control: $box versus $last" }
        $last = $box
    }
}
function Test-LayoutSizes([string]$screen) {
    $scale = [ZvukopisLayoutNative]::GetDpiForWindow($process.MainWindowHandle) / 96.0
    foreach ($size in @(@(1040,700),@(800,560),@(720,510))) {
        # A high-DPI window can exceed the physical display. Fit it in the
        # monitor work area and keep checking actual bounds and every control.
        $area = [ZvukopisLayoutNative]::GetWorkArea()
        $w = [Math]::Min([int]($size[0]*$scale), [int]($area.Right-$area.Left-8))
        $h = [Math]::Min([int]($size[1]*$scale), [int]($area.Bottom-$area.Top-8))
        if (![ZvukopisLayoutNative]::SetWindowPos($process.MainWindowHandle,[IntPtr]::Zero,($area.Left+4),($area.Top+4),$w,$h,20)) {
            throw 'Resize failed.'
        }
        Start-Sleep -Milliseconds 750
        $actual = $window.Current.BoundingRectangle
        if ([Math]::Abs($actual.Width-$w) -gt 20 -or [Math]::Abs($actual.Height-$h) -gt 20) {
            throw "Resize missed target $w x $h with $actual"
        }
        if ($screen -eq 'Library') {
            Assert-LayoutGroup @('SidebarToggle','LibrarySearch','ImportButton','RecordButton','AppMenu')
            Assert-LayoutGroup @('SortButton','GridButton','ListButton')
            Assert-LayoutGroup @('CardMenu')
        } else {
            Assert-LayoutGroup @('TitleText','MoreButton','UndoButton','RedoButton','ExportFormat','ExportButton')
            Assert-LayoutGroup @('Search','Previous','Next')
            Assert-LayoutGroup @('CenterCursor','TrackMenu','Speed','Follow')
            Assert-LayoutGroup @('AnalyzeButton')
        }
        Write-Output "OK $screen $language $w x $h physical pixels, DPI scale $scale"
    }
}
try {
    $env:ZVUKOPIS_EXIT_ON_CLOSE = '1'
    $env:ZVUKOPIS_NO_NETWORK = '1'
    $env:ZVUKOPIS_RESOURCES = $null
    foreach ($language in 'ru','en') {
        $library = Join-Path $dir $language
        New-Item -ItemType Directory -Path $library -Force | Out-Null
        $env:ZVUKOPIS_LIBRARY = $library
        $env:ZVUKOPIS_TRACE = Join-Path $library 'layout.log'
        $theme = if ($language -eq 'en') { 2 } else { 1 }
        $preferences = @{english=($language -eq 'en'); theme=$theme; usage=$false; diagnostics=$false; updates=$false}
        [IO.File]::WriteAllText("$library\Desktop.json",($preferences | ConvertTo-Json),$utf8)
        $layout = @{grid=($language -eq 'ru');sidebar=$true;sort=1;speed=1.25;notifications=$false;captions=$false;systemLanguage=$false}
        [IO.File]::WriteAllText("$library\DesktopView.json",($layout | ConvertTo-Json),$utf8)
        $record = @{
            id=[guid]::NewGuid().ToString(); model='gigaam-v4-e2e-rnnt'; language='ru'; diarize=$false; wantsMinutes=$false;
            title='Quarterly meeting - longer sample title for screen layout checks'; created=794080851.25;
            source=([uri](Join-Path $library 'fixture.mp3')).AbsoluteUri;
            transcript=@{names=@('Example'); phrases=@(@{id=[guid]::NewGuid().ToString(); start=0.2; end=2.6; speaker=0; text='Test phrase'})}
        }
        $record['status'] = ConvertFrom-Json '"\u0413\u043e\u0442\u043e\u0432\u043e"'
        $data = @{initialized=$true; projects=@(); recordings=@($record)} | ConvertTo-Json -Depth 8
        [IO.File]::WriteAllText("$library\Library.json",$data,$utf8)
        $process = Start-Process -FilePath $assembly -WorkingDirectory $library -PassThru
        $deadline = [DateTime]::UtcNow.AddSeconds(90)
        do {
            Start-Sleep -Milliseconds 300
            $process.Refresh()
            if ($process.HasExited) { throw 'Unexpected exit during startup.' }
        } while ($process.MainWindowHandle -eq [IntPtr]::Zero -and [DateTime]::UtcNow -lt $deadline)
        if ($process.MainWindowHandle -eq [IntPtr]::Zero) { throw 'No test window.' }
        $window = [Windows.Automation.AutomationElement]::FromHandle($process.MainWindowHandle)
        [void](Find-LayoutControl 'AppMenu' 60)
        Test-LayoutSizes 'Library'
        Invoke-LayoutControl 'CardMenu'
        Invoke-LayoutControl 'OpenEditor'
        [void](Find-LayoutControl 'TitleText')
        if ($language -eq 'en') {
            foreach ($label in 'Back to library','Save title','Find in transcript (Ctrl+F)') {
                $condition = [Windows.Automation.PropertyCondition]::new(
                    [Windows.Automation.AutomationElement]::NameProperty, $label)
                $translated = $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
                if (!$translated) { throw "Missing localized control name: $label" }
            }
            Write-Output 'OK English editor accessibility names and search shortcut'
        }
        Test-LayoutSizes 'Editor'
        if (!$process.CloseMainWindow() -or !$process.WaitForExit(30000) -or $process.ExitCode -ne 0) {
            throw 'Normal exit failed.'
        }
    }
} finally {
    if ($priorDpi -ne [IntPtr]::Zero) { [void][ZvukopisLayoutNative]::SetThreadDpiAwarenessContext($priorDpi) }
    foreach ($key in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($key,$previous[$key],'Process')
    }
    if ($process -and !$process.HasExited) {
        $process.Refresh()
        if (!$process.HasExited -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
            [void]$process.CloseMainWindow()
            [void]$process.WaitForExit(30000)
        }
    }
    if ((!$process -or $process.HasExited) -and (Test-Path -LiteralPath $dir)) {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}

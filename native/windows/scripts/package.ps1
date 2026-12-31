param(
    [Parameter(Mandatory=$true)][string]$Output,
    [string]$Tools = 'C:\dev\tools',
    [string]$Thumbprint,
    [switch]$LocalTest,
    [switch]$StageOnly
)
$ErrorActionPreference = 'Stop'
if (!$LocalTest -and ($Thumbprint -notmatch '^[A-Fa-f0-9]{40}$')) {
    throw 'A Windows code-signing certificate is required for release packaging.'
}
$project = (Resolve-Path "$PSScriptRoot\..").Path
$version = ([xml](Get-Content "$project\Zvukopis.csproj" -Raw)).Project.PropertyGroup.Version
$destination = [IO.Path]::GetFullPath($Output)
if (Test-Path "$destination\publish") { throw 'Use a fresh output directory.' }
$publish = (New-Item -ItemType Directory -Path "$destination\publish" -Force).FullName
& dotnet publish "$project\Zvukopis.csproj" -c Release -r win-x64 -p:Platform=x64 --self-contained true `
    -p:WindowsAppSDKSelfContained=true -p:DebugType=None -o $publish
if ($LASTEXITCODE) { throw 'Self-contained publish failed.' }
$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$crt = Get-ChildItem "$vs\VC\Redist\MSVC\*\x64\Microsoft.VC143.CRT" `
    -Directory | Sort-Object FullName -Descending | Select-Object -First 1
if (!$crt) { throw 'The VS 2022 x64 CRT redistributable is required.' }
Copy-Item "$($crt.FullName)\*.dll" $publish -Force
foreach ($name in 'ffmpeg.exe','ffprobe.exe') { Copy-Item "$Tools\$name" $publish }
Copy-Item "$project\installer\THIRD-PARTY.txt" $publish
foreach ($name in 'Zvukopis.exe','zvuk_ffi.dll','zvuk-worker.exe','ScreenRecorderLib.dll','coreclr.dll',
                  'App.xbf','MainWindow.xbf','LibraryPage.xbf','EditorPage.xbf','Zvukopis.pri',
                  'Microsoft.UI.Xaml.dll','Resources\Cover-0.jpg','Resources\Transcribe-LICENSE.txt','vcruntime140.dll') {
    if (!(Test-Path "$publish\$name" -PathType Leaf)) { throw "Missing component: $name" }
}
function Sign([string]$file) {
    if ($LocalTest) { return }
    & signtool sign /sha1 $Thumbprint /fd SHA256 /tr http://timestamp.digicert.com /td SHA256 $file
    if ($LASTEXITCODE) { throw 'Authenticode signing failed.' }
    & signtool verify /pa /all $file
    if ($LASTEXITCODE) { throw 'Authenticode verification failed.' }
}
foreach ($name in 'Zvukopis.exe','zvuk_ffi.dll','zvuk-worker.exe') { Sign "$publish\$name" }
if ($StageOnly) { return }
$artifact = "$destination\Zvukopis-$version-windows-x64.exe"
& makensis "/DVERSION=$version" "/DPAYLOAD=$publish" "/DARTIFACT=$artifact" "$project\installer\setup.nsi"
if ($LASTEXITCODE) { throw 'Setup build failed.' }
Sign $artifact
Get-FileHash $artifact -Algorithm SHA256

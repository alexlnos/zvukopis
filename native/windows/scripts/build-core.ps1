param(
    [switch]$Asr,
    [switch]$Clean,
    [switch]$Vulkan
)

$ErrorActionPreference = 'Stop'
if ($Vulkan) {
    if (!$env:VULKAN_SDK -or
        !(Test-Path -LiteralPath "$env:VULKAN_SDK\Bin\glslc.exe" -PathType Leaf) -or
        !(Test-Path -LiteralPath "$env:VULKAN_SDK\Lib\vulkan-1.lib" -PathType Leaf)) {
        throw 'Vulkan ASR requires the x64 Vulkan SDK with glslc. Check VULKAN_SDK or use -Asr for CPU.'
    }
}
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$vsdev = "$vs\Common7\Tools\VsDevCmd.bat"
$core = (Resolve-Path "$PSScriptRoot\..\..\..\core").Path
$cargoBin = "$env:USERPROFILE\.cargo\bin"
$cmakeBin = "$vs\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin"
if (-not (Test-Path $vsdev)) { throw "Visual Studio developer tools were not found: $vsdev" }
if (-not (Test-Path "$cargoBin\cargo.exe")) { throw "Rust Cargo was not found: $cargoBin" }
if ($Clean) {
    & "$cargoBin\cargo.exe" clean --manifest-path "$core\Cargo.toml"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
$features = if ($Vulkan) { '--features vulkan' } elseif ($Asr) { '--features asr' } else { '' }
$command = 'call "{0}" -arch=x64 -host_arch=x64 && set "PATH={1};{2};%PATH%" && cd /d "{4}" && cargo build --locked --release -p zvuk-ffi {3}' `
    -f $vsdev, $cargoBin, $cmakeBin, $features, $core
cmd.exe /d /s /c $command
exit $LASTEXITCODE

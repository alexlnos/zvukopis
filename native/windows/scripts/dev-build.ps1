param(
    [switch]$Diagnostic,
    [switch]$Full,
    [switch]$Clean
)

$ErrorActionPreference = 'Stop'
$env:DOTNET_ROOT = 'C:\dotnet'
$env:PATH = "$env:DOTNET_ROOT;$env:PATH"
$project = 'C:\dev\native\windows'
if ($Clean) {
    Remove-Item "$project\obj", "$project\bin" -Recurse -Force -ErrorAction SilentlyContinue
}
Set-Location $project

if ($Diagnostic) {
    $compiler = Get-ChildItem "$env:USERPROFILE\.nuget\packages\microsoft.windowsappsdk.winui" `
        -Filter XamlCompiler.exe -Recurse | Select-Object -First 1
    if (-not $compiler) { throw 'XamlCompiler.exe was not found' }
    Write-Output "Compiler: $($compiler.FullName)"
    $inputJson = 'obj\x64\Release\net10.0-windows10.0.19041.0\input.json'
    $outputJson = 'obj\x64\Release\net10.0-windows10.0.19041.0\output.json'
    & $compiler.FullName $inputJson $outputJson
    Write-Output "Exit code: $LASTEXITCODE"
    exit $LASTEXITCODE
}

if ($Full) {
    $msbuild = 'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\MSBuild\Current\Bin\MSBuild.exe'
    if (-not (Test-Path $msbuild)) { throw "MSBuild was not found: $msbuild" }
    & $msbuild Zvukopis.csproj /p:Configuration=Release /v:m
    exit $LASTEXITCODE
}

& C:\dotnet\dotnet build Zvukopis.csproj -c Release -p:Platform=x64
exit $LASTEXITCODE

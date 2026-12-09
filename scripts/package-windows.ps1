param(
    [ValidateSet('win-x64', 'win-arm64')]
    [string]$Runtime = 'win-x64',

    [string]$Dotnet = 'dotnet'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$project = Join-Path $repo 'windows/OpenInbox.Windows/OpenInbox.Windows.csproj'
$output = Join-Path $repo "dist/windows-$Runtime"

& $Dotnet publish $project -c Release -r $Runtime --self-contained true -o $output `
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true `
    -p:DebugType=None -p:DebugSymbols=false
if ($LASTEXITCODE -ne 0) {
    throw "Open Inbox publish failed with exit code $LASTEXITCODE."
}

Write-Output (Join-Path $output 'OpenInbox.exe')

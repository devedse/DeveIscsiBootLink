#Requires -Version 7.0
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$tools = Join-Path $root '.tools'
New-Item -ItemType Directory -Path $tools -Force | Out-Null
$nuget = Join-Path $tools 'nuget-8.0.1.exe'
if (-not (Test-Path $nuget))
{
    Invoke-WebRequest 'https://dist.nuget.org/win-x86-commandline/v8.0.1/nuget.exe' -OutFile $nuget
}
if ((Get-FileHash -LiteralPath $nuget -Algorithm SHA256).Hash -ine '9d5477e6945035f9200391f20e42446590f8eab173a0fef5dd34c00e6f2e67b7') {
    throw 'Unexpected NuGet 8.0.1 binary.'
}
& $nuget restore (Join-Path $PSScriptRoot 'packages.config') -PackagesDirectory (Join-Path $root '.packages') -ConfigFile (Join-Path $root 'NuGet.Config') -NonInteractive
if ($LASTEXITCODE)
{
    throw "Toolchain restore failed: $LASTEXITCODE"
}

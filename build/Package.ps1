#Requires -Version 7
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Stage, [Parameter(Mandatory)][string]$OutputDirectory,
      [Parameter(Mandatory)][version]$Version, [Parameter(Mandatory)][ValidateSet('Lab','Microsoft')][string]$Kind,
      [Parameter(Mandatory)][string]$Thumbprint)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$name = 'DeveIscsiBootLink'
# Inf2Cat lowercases the name on Windows. Linux image injectors use exact ZIP paths.
$catalog = Get-ChildItem -LiteralPath "$Stage/driver" -File | Where-Object Name -eq "$name.cat"
if ($catalog.Name -cne "$name.cat") {
    Move-Item -LiteralPath $catalog.FullName -Destination "$Stage/driver/catalog.tmp"
    Move-Item -LiteralPath "$Stage/driver/catalog.tmp" -Destination "$Stage/driver/$name.cat"
}
Copy-Item "$root/deploy","$root/docs" $Stage -Recurse
Copy-Item "$root/LICENSE","$root/README.md" $Stage
$files = foreach ($ext in 'sys','inf','cat','pdb') {
    $relative = "driver/$name.$ext"
    [ordered]@{path=$relative;sha256=(Get-FileHash "$Stage/$relative" -Algorithm SHA256).Hash}
}
[ordered]@{
    schema = 1; name = $name; version = $Version.ToString(); architecture = 'amd64'
    signing = $Kind; signerThumbprint = $Thumbprint; files = @($files)
} | ConvertTo-Json -Depth 4 | Set-Content "$Stage/package.json" -Encoding utf8
Compress-Archive -Path "$Stage/*" -DestinationPath "$OutputDirectory/$name-$Version-x64-$Kind.zip"

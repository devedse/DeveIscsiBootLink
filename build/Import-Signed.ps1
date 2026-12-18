#Requires -Version 7
# Local, offline handoff from the publisher. No private key or Partner Center access.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Manifest,
    [Parameter(Mandatory)][string]$SignedZip,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedZipSha256
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/SignatureChecks.ps1"
$root = Split-Path $PSScriptRoot -Parent
$name = 'DeveIscsiBootLink'
$record = Get-Content -LiteralPath $Manifest -Raw | ConvertFrom-Json
$version = [version]$record.version
$label = "$name-$version-x64"
if ($record.cab -cne "$label-attestation-unsigned.cab" -or $record.commit -notmatch '^[0-9a-f]{40}$') {
    throw 'Unexpected CAB manifest.'
}
$cab = Join-Path (Split-Path (Resolve-Path $Manifest).Path -Parent) $record.cab
if ((Get-FileHash -LiteralPath $cab).Hash -ine $record.cabSha256 -or
    (Get-FileHash -LiteralPath $SignedZip).Hash -ine $ExpectedZipSha256) { throw 'Archive hash mismatch.' }
& git -C $root merge-base --is-ancestor $record.commit HEAD
if ($LASTEXITCODE) { throw 'The submission must come from this branch history.' }
& git -C $root diff --quiet $record.commit -- driver build/Build.ps1 build/packages.config build/Drivers.ddf
if ($LASTEXITCODE) { throw 'Driver or build inputs changed since submission.' }
& "$PSScriptRoot/Restore-Toolchain.ps1"
$signTool = "$root/.packages/Microsoft.Windows.SDK.CPP.10.0.28000.3231/c/bin/10.0.28000.0/x64/signtool.exe"
$work = "$root/artifacts/returned/$([guid]::NewGuid().ToString('N'))"
$driver = "$work/stage/driver"
$out = "$work/output"
New-Item $driver,$out -ItemType Directory -Force | Out-Null
& 7z.exe x $cab "-o$work/unsigned"
if ($LASTEXITCODE) { throw 'CAB extraction failed.' }
$submitted = "$work/unsigned/$name"
foreach ($ext in 'sys','inf','pdb','cat') {
    $file = @($record.files | Where-Object path -eq "$name/$name.$ext")
    if ($file.Count -ne 1 -or (Get-FileHash -LiteralPath "$submitted/$name.$ext").Hash -ine $file[0].sha256) {
        throw "Unexpected submitted $ext"
    }
}
$archive = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $SignedZip).Path)
try {
    foreach ($ext in 'sys','inf','cat') {
        $matchesFound = @($archive.Entries | Where-Object Name -eq "$name.$ext")
        if ($matchesFound.Count -ne 1 -or $matchesFound[0].Length -gt 16MB) { throw "Unexpected returned $ext" }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($matchesFound[0], "$driver/$name.$ext")
    }
} finally { $archive.Dispose() }
Copy-Item "$submitted/$name.pdb" $driver
Assert-SignedImage "$submitted/$name.sys" "$driver/$name.sys"
if ((Get-FileHash "$submitted/$name.inf").Hash -ne (Get-FileHash "$driver/$name.inf").Hash -or
    (Get-Item "$driver/$name.sys").VersionInfo.FileVersion -ne $version.ToString()) {
    throw 'Returned package differs from submitted INF or version.'
}
& "$PSScriptRoot/Test-DriverSymbols.ps1" -Driver "$driver/$name.sys" -Symbols "$driver/$name.pdb"
foreach ($ext in 'cat','sys') {
    $sig = Get-AuthenticodeSignature "$driver/$name.$ext"
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'CN=Microsoft Windows Hardware Compatibility Publisher(,|$)') {
        throw "Expected a trusted Microsoft hardware publisher signature on $ext"
    }
    & $signTool verify /kp "/v" "$driver/$name.$ext"
    if ($LASTEXITCODE) { throw "Kernel policy verification failed on $ext" }
}
$thumbprint = $sig.SignerCertificate.Thumbprint
foreach ($ext in 'inf','sys') {
    & $signTool verify /kp /c "$driver/$name.cat" "$driver/$name.$ext"
    if ($LASTEXITCODE) { throw "Catalog verification failed on $ext" }
}
& "$PSScriptRoot/Package.ps1" -Stage "$work/stage" -OutputDirectory $out -Version $version -Kind Microsoft -Thumbprint $thumbprint
[ordered]@{
    source=$record.commit; submission=$record.cabSha256; returned=$ExpectedZipSha256
    publisher=$thumbprint; package=(Get-FileHash "$out/$label-Microsoft.zip").Hash
} | ConvertTo-Json | Set-Content "$out/$label-Microsoft.json" -Encoding utf8
Write-Host "Verified package at $out"

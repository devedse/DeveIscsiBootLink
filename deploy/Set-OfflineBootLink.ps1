#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z]:\\Windows$')][string]$WindowsDirectory,
    [Parameter(Mandatory)][string]$Profile,
    [ValidateSet('Inspect','Install','Remove')][string]$Action='Inspect',
    [ValidateSet('Observe','Linked','BootPaging')][string]$Mode='Observe',
    [switch]$AllowLab,
    [switch]$DisposableSnapshot
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/BootLink.ps1"
. "$PSScriptRoot/Registration.ps1"
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Use native x64 PowerShell.' }
$plan = New-BootLinkPlan (Get-Content -LiteralPath $Profile -Raw | ConvertFrom-Json) $Mode
if ($WindowsDirectory.Substring(0,2) -eq $env:SystemDrive -or !$DisposableSnapshot) {
    throw 'Only an offline, disposable Windows snapshot on another drive is supported.'
}
$hive = "$WindowsDirectory\System32\config\SYSTEM"
$destination = Join-Path $WindowsDirectory $plan.service.ImagePath
foreach ($path in $WindowsDirectory,"$WindowsDirectory\System32","$WindowsDirectory\System32\config",
    "$WindowsDirectory\System32\drivers",$hive) {
    if ((Get-Item -Force -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Refusing a reparse point: $path"
    }
}
$hash = $null
if ($Action -eq 'Install') {
    $package = Split-Path $PSScriptRoot -Parent
    $info = Get-Content -LiteralPath "$package\package.json" -Raw | ConvertFrom-Json
    if ($info.schema -ne 1 -or $info.name -cne $plan.serviceName -or $info.architecture -ne 'amd64' -or
        $info.signing -notin 'Lab','Microsoft') { throw 'Unsupported package.' }
    if ($info.signing -eq 'Lab' -and !$AllowLab) { throw 'Test-signed lab package. Explicit -AllowLab required.' }
    $source = "$package\driver\DeveIscsiBootLink.sys"
    $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    $item = @($info.files | Where-Object path -eq 'driver/DeveIscsiBootLink.sys')
    if ($item.Count -ne 1 -or $item[0].sha256 -ine $hash -or
        (Get-Item $source).VersionInfo.FileVersion -ne $info.version) { throw 'Wrong driver hash or version.' }
    $signature = Get-AuthenticodeSignature -LiteralPath $source
    if (!$signature.SignerCertificate -or $signature.SignerCertificate.Thumbprint -ine $info.signerThumbprint -or
        $signature.Status -eq 'HashMismatch') { throw 'Unexpected driver signature.' }
    if ($info.signing -eq 'Lab' -and ($signature.SignerCertificate.Subject -notlike 'CN=DeveIscsiBootLink disposable lab *' -or
        (Get-FileHash -LiteralPath "$package\Lab.cer" -Algorithm SHA1).Hash -ine $info.signerThumbprint)) {
        throw 'Lab certificate does not match the disposable signer.'
    }
    if ($info.signing -eq 'Microsoft' -and ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notmatch 'CN=Microsoft Windows Hardware Compatibility Publisher(,|$)')) {
        throw 'Microsoft signature validation failed.'
    }
    if (Test-Path -LiteralPath $destination) {
        if (((Get-Item -Force $destination).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ine $hash) {
            throw 'Different binary already exists. Review the old installation before changing it.'
        }
    }
}
if (!$PSCmdlet.ShouldProcess($WindowsDirectory, "$Action disk-specific BootLink registration")) { return }
$mount = 'BootLink_' + [guid]::NewGuid().ToString('N')
$reg = "$env:SystemRoot\System32\reg.exe"
& $reg load "HKLM\$mount" $hive | Out-Null
if ($LASTEXITCODE) { throw 'Could not load the offline SYSTEM hive.' }
$system = $null
try {
    $system = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($mount, ($Action -ne 'Inspect'))
    if (!$system) { throw 'Loaded hive unavailable.' }
    if ($Action -eq 'Install' -and !(Test-Path -LiteralPath $destination)) {
        $temp = "$destination.$mount.tmp"
        try {
            $file = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
            try {
                $bytes = [IO.File]::ReadAllBytes($source)
                $file.Write($bytes, 0, $bytes.Length)
                $file.Flush($true)
            } finally { $file.Dispose() }
            if ((Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash -ine $hash) { throw 'Staged binary mismatch.' }
            [IO.File]::Move($temp, $destination)
        } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
    }
    Set-BootLinkRegistration $system $plan $Action $hash
    if ($Action -eq 'Remove') {
        Write-Host 'Driver file retained for other control sets. See recovery instructions before deleting it.'
    }
} finally {
    if ($system) { $system.Dispose() }
    & $reg unload "HKLM\$mount" | Out-Null
    if ($LASTEXITCODE) { throw "Unload HKLM\$mount manually before disconnecting the snapshot." }
}

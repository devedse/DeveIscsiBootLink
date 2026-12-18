#Requires -Version 5.1
#Requires -RunAsAdministrator
# Exercise the exact packaged script on a synthetic, isolated registry hive only.
param([Parameter(Mandatory)][string]$LabZip)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$temp = Join-Path ([IO.Path]::GetTempPath()) ('BootLinkLab_' + [guid]::NewGuid().ToString('N'))
$drive = $null
try {
    New-Item "$temp/image/Windows/System32/config","$temp/image/Windows/System32/drivers" -ItemType Directory -Force | Out-Null
    Expand-Archive -LiteralPath $LabZip -DestinationPath "$temp/kit"
    & "$PSScriptRoot/Registration.ps1" -SaveHive "$temp/image/Windows/System32/config/SYSTEM"
    foreach ($candidate in 'Y:','X:','W:','V:') {
        if (![IO.Directory]::Exists("$candidate\")) {
            & subst.exe $candidate "$temp\image"
            if (!$LASTEXITCODE) { $drive = $candidate; break }
        }
    }
    if (!$drive) { throw 'No scratch drive available.' }
    $profile = @{
        schema=2;adapterInstanceId='ROOT\ISCSIPRT\0000';architecture='amd64';diskInstanceId='SCSI\Disk&Ven_Example&Prod_Lab\1&2&3'
        nicInstanceId='USB\VID_1234&PID_0001\Example';nicInterface='\??\Example'
    }
    $profile | ConvertTo-Json | Set-Content "$temp/profile.json" -Encoding UTF8
    $tool = "$temp/kit/deploy/Set-OfflineBootLink.ps1"
    $options = @{ Profile="$temp/profile.json"; WindowsDirectory="$drive\Windows"; DisposableSnapshot=$true }
    $refused = $false
    try { & $tool @options -Action Install } catch { $refused=$_.Exception.Message -like '*AllowLab*' }
    if (!$refused) { throw 'Lab package gate not enforced.' }
    $before = & $tool @options
    if ($before.ServicePresent) { throw 'Unexpected service.' }
    $first = & $tool @options -Action Install -AllowLab
    if ($first.Mode -ne 1 -or !$first.ServicePresent) { throw 'Default mode did not install.' }
    $null = & $tool @options -Action Install -Mode Linked -AllowLab
    $again = & $tool @options
    if ($again.Mode -ne 2 -or $again.BootLinkSchema -ne 2 -or
        ($again.AdapterUpperFilters -join ',') -cne 'existing,DeveIscsiBootLink' -or ($again.UpperFilters -join ',') -cne 'partmgr,another,DeveIscsiBootLink') {
        throw 'Failed to persist mode or preserve other filters.'
    }
    $after = & $tool @options -Action Remove
    if ($after.ServicePresent -or ($after.AdapterUpperFilters -join ',') -cne 'existing' -or ($after.UpperFilters -join ',') -cne 'partmgr,another') { throw 'Failed rollback.' }
    Add-Content "$temp/kit/driver/DeveIscsiBootLink.sys" 'modified'
    $refused = $false
    try { & $tool @options -Action Install -AllowLab } catch { $refused=$_.Exception.Message -like '*hash or version*' }
    if (!$refused) { throw 'Tampered binaries must be rejected.' }
    Write-Host 'Lab archive deployment and tamper checks passed on a synthetic offline SYSTEM hive.'
} finally {
    if ($drive) { & subst.exe $drive /D }
    if (Test-Path $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}

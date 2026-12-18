# Exercise the discovery script with no access to real disks or network devices.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tool = Join-Path $PSScriptRoot '../deploy/Get-BootLinkProfile.ps1'
$diskId = 'SCSI\Disk&Ven_Example&Prod_Lab\1&2&3'
$parentId = 'ROOT\ISCSIPRT\0001'
$nicId = 'USB\VID_1234&PID_1234\example'
$scenario = 'normal'

function Get-Disk { [pscustomobject]@{Number=3;IsBoot=$true;BusType='iSCSI'} }
function Get-CimInstance($ClassName,$Filter) {
    if ($ClassName -ne 'Win32_DiskDrive' -or $Filter -ne 'Index=3') { throw 'Unexpected disk lookup' }
    [pscustomobject]@{PNPDeviceID=$diskId}
}
function Get-PnpDeviceProperty($InstanceId,$KeyName) {
    if ($InstanceId -eq $diskId -and $KeyName -eq 'DEVPKEY_Device_Parent') {
        [pscustomobject]@{Data=$parentId}
        if ($scenario -eq 'two parents') { [pscustomobject]@{Data='ROOT\ISCSIPRT\0000'} }
    } elseif ($InstanceId -eq $parentId -and $KeyName -eq 'DEVPKEY_Device_Service') {
        $value = if ($scenario -eq 'wrong service') { 'storahci' } else { 'iScsiPrt' }
        [pscustomobject]@{Data=$value}
    } elseif ($InstanceId -eq $nicId -and $KeyName -eq 'DEVPKEY_Device_BusTypeGuid') {
        [pscustomobject]@{Data='9d7debbc-c85d-11d1-9eb4-006008c3a19a'}
    } else { throw 'Unexpected device property query' }
}
function Get-PnpDevice($InstanceId,[switch]$PresentOnly) {
    if (!$PresentOnly -or $InstanceId -ne $parentId) { throw 'Unexpected parent query' }
    [pscustomobject]@{Class='SCSIAdapter'}
}
function Get-IscsiConnection($Disk) {
    if ($Disk.Number -ne 3) { throw 'Wrong disk' }
    [pscustomobject]@{InitiatorPortNumber=41234;TargetPortNumber=3260}
    if ($scenario -eq 'two connections') { [pscustomobject]@{InitiatorPortNumber=41235;TargetPortNumber=3260} }
}
function Get-NetTCPConnection($State,$LocalPort,$RemotePort) { [pscustomobject]@{LocalAddress='192.0.2.10'} }
function Get-NetIPAddress($IPAddress) { [pscustomobject]@{InterfaceIndex=16} }
function Get-NetAdapter([switch]$Physical) { [pscustomobject]@{ifIndex=16;PnPDeviceID=$nicId} }
Add-Type -TypeDefinition @'
namespace BootLink {
    public static class Interfaces {
        public static string[] Present(string instance) { return new [] { @"\\?\Example" }; }
    }
}
'@
$oldArchitecture = $env:PROCESSOR_ARCHITECTURE
try {
    $env:PROCESSOR_ARCHITECTURE = 'AMD64'
    $result = & $tool -Plan -Mode Linked | ConvertFrom-Json
    if ($result.parameters.AdapterInstanceId -ne $parentId -or $result.parameters.DiskInstanceId -ne $diskId -or
        $result.parameters.NicInstanceId -ne $nicId -or $result.parameters.NicInterface -cne '\??\Example' -or
        $result.parameters.Mode -ne 2 -or $result.schema -ne 2) { throw 'Wrong discovery result.' }
    foreach ($scenario in 'wrong service','two parents','two connections') {
        $rejected = $false
        try { $null = & $tool } catch { $rejected = $true }
        if (!$rejected) { throw "Accepted $scenario" }
    }
    Write-Host 'Profile capture, wrong adapter and ambiguity checks passed.'
} finally { $env:PROCESSOR_ARCHITECTURE = $oldArchitecture }

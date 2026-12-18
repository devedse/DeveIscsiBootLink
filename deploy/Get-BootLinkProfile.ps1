#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param([string]$OutFile, [ValidateSet('Observe','Linked')][string]$Mode='Observe', [switch]$Plan)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/BootLink.ps1"
function Get-Only($Items,[string]$What) {
    $all = @($Items | Where-Object { $null -ne $_ })
    if ($all.Count -ne 1) { throw "Need one $What, got $($all.Count). No automatic choice is safe." }
    $all[0]
}
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'Use native x64 PowerShell.' }
$disk = Get-Only (Get-Disk | Where-Object IsBoot) 'Windows boot disk'
if ($disk.BusType -ne 'iSCSI') { throw 'Windows is not booted over iSCSI.' }
$drive = Get-Only (Get-CimInstance Win32_DiskDrive -Filter "Index=$($disk.Number)") 'disk instance'
$adapter = Get-Only (Get-PnpDeviceProperty -InstanceId $drive.PNPDeviceID -KeyName DEVPKEY_Device_Parent).Data 'disk parent'
$parent = Get-Only (Get-PnpDevice -PresentOnly -InstanceId $adapter) 'live iSCSI adapter'
$service = (Get-PnpDeviceProperty -InstanceId $adapter -KeyName DEVPKEY_Device_Service).Data
if ($parent.Class -ne 'SCSIAdapter' -or $service -ine 'iScsiPrt') {
    throw 'The boot disk parent is not the Microsoft iSCSI adapter.'
}
$connection = Get-Only (Get-IscsiConnection -Disk $disk) 'iSCSI connection for the boot disk'
$tcp = Get-Only (Get-NetTCPConnection -State Established -LocalPort $connection.InitiatorPortNumber -RemotePort $connection.TargetPortNumber) 'established boot TCP path'
$address = Get-Only (Get-NetIPAddress -IPAddress $tcp.LocalAddress) 'initiator IP interface'
$nic = Get-Only (Get-NetAdapter -Physical | Where-Object { $_.ifIndex -eq $address.InterfaceIndex }) 'physical boot adapter'
$id = $nic.PnPDeviceID
$bus = (Get-PnpDeviceProperty -InstanceId $id -KeyName DEVPKEY_Device_BusTypeGuid).Data
if ([guid]$bus -ne [guid]'9d7debbc-c85d-11d1-9eb4-006008c3a19a') { throw 'The active boot adapter is not USB.' }
if (!('BootLink.Interfaces' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace BootLink {
    public static class Interfaces {
        [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
        static extern uint CM_Get_Device_Interface_List_SizeW(out uint n,ref Guid g,string id,uint flags);
        [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
        static extern uint CM_Get_Device_Interface_ListW(ref Guid g,string id,[Out] char[] paths,uint n,uint flags);
        public static string[] Present(string instance) {
            var g = new Guid("cac88484-7515-4c03-82e6-71a87abac361");
            uint n;
            if (CM_Get_Device_Interface_List_SizeW(out n,ref g,instance,0)!=0 || n==0 || n>65536)
                throw new InvalidOperationException("Cannot size active NET interface list.");
            var paths = new char[n];
            if (CM_Get_Device_Interface_ListW(ref g,instance,paths,n,0)!=0)
                throw new InvalidOperationException("Cannot enumerate NET interfaces.");
            return new string(paths).Split(new[]{'\0'},StringSplitOptions.RemoveEmptyEntries);
        }
    }
}
'@
}
$path = Get-Only ([BootLink.Interfaces]::Present($id)) 'active NET device interface'
if (!$path.StartsWith('\\?\')) { throw 'Unexpected Win32 device interface prefix.' }
$profile = [ordered]@{
    schema=2; architecture='amd64'; diskInstanceId=$drive.PNPDeviceID; adapterInstanceId=$adapter
    nicInstanceId=$id; nicInterface=('\??\' + $path.Substring(4))
}
Assert-BootLinkProfile $profile
if ($Plan) { $result = New-BootLinkPlan $profile $Mode } else { $result = $profile }
$json = $result | ConvertTo-Json -Depth 5
if ($OutFile) { Set-Content -LiteralPath $OutFile -Value $json -Encoding UTF8 } else { $json }

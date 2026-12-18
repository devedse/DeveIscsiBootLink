# A private temporary registry tree. No system devices, service registration or driver load.
#Requires -Version 5.1
param([string]$SaveHive)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../deploy/BootLink.ps1"
. "$PSScriptRoot/../deploy/Registration.ps1"
function Require([bool]$ok) { if (!$ok) { throw "Registry assertion failed at $($MyInvocation.ScriptLineNumber)" } }
function Refuses([scriptblock]$Operation) {
    $rejected=$false
    try { & $Operation | Out-Null } catch { $rejected=$true }
    Require $rejected
}
$profile = @{
    schema=1;architecture='amd64';diskInstanceId='SCSI\Disk&Ven_Example&Prod_Lab\1&2&3'
    nicInstanceId='USB\VID_1234&PID_0001\Example';nicInterface='\??\Example'
}
$plan = New-BootLinkPlan $profile Observe
$hash = '0' * 64
$base = 'Software\BootLinkTest_' + [guid]::NewGuid().ToString('N')
$root = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($base)
try {
    $key = $root.CreateSubKey('Select')
    $key.SetValue('Default',2,'DWord')
    $key.Dispose()
    $control = $root.CreateSubKey('ControlSet002')
    $disk = $control.CreateSubKey($plan.diskKey)
    $disk.SetValue('ClassGUID','{4d36e967-e325-11ce-bfc1-08002be10318}')
    $disk.SetValue('Service','disk')
    $disk.SetValue('UpperFilters',[string[]]@('partmgr','another'),'MultiString')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $nic = $control.CreateSubKey($plan.nicKey)
    $nic.SetValue('ClassGUID','{4d36e972-e325-11ce-bfc1-08002be10318}')
    $driverKey = '{4d36e972-e325-11ce-bfc1-08002be10318}\0010'
    $nic.SetValue('Driver',$driverKey)
    $nic.Dispose()
    $network = $control.CreateSubKey("Control\Class\$driverKey")
    $network.SetValue('ExcludeFromPagingPath',1,'DWord')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $network.DeleteValue('ExcludeFromPagingPath')
    $network.Dispose()
    $before = Set-BootLinkRegistration $root $plan Inspect
    Require (!$before.ServicePresent -and $before.ControlSet -eq 'ControlSet002')
    if ($SaveHive) {
        $root.Flush()
        & reg.exe save "HKCU\$base" $SaveHive /y | Out-Null
        if ($LASTEXITCODE) { throw 'Save synthetic hive failed.' }
    }
    foreach ($mode in 'Observe','Linked','BootPaging','BootPaging') {
        $plan = New-BootLinkPlan $profile $mode
        $result = Set-BootLinkRegistration $root $plan Install $hash
        Require ($result.ServicePresent -and $result.Mode -eq $plan.parameters.Mode)
        Require (($result.UpperFilters -join ',') -ceq 'partmgr,another,DeveIscsiBootLink')
        $service = $control.OpenSubKey('Services\DeveIscsiBootLink')
        Require ($service.GetValueKind('ImagePath') -eq 'ExpandString' -and $service.GetValue('Start') -eq 0)
        $service.Dispose()
    }
    Refuses { Set-BootLinkRegistration $root $plan Install ('1'*64) }
    $disk.SetValue('UpperFilters',[string[]]@('partmgr','DeveIscsiBootLink','another','later'),'MultiString')
    $result = Set-BootLinkRegistration $root $plan Remove
    Require (!$result.ServicePresent -and ($result.UpperFilters -join ',') -ceq 'partmgr,another,later')
    $disk.DeleteValue('UpperFilters')
    $null = Set-BootLinkRegistration $root $plan Install $hash
    $null = Set-BootLinkRegistration $root $plan Remove
    Require ($disk.GetValueNames() -notcontains 'UpperFilters')
    $disk.SetValue('UpperFilters','wrong type','String')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $disk.Dispose()
    $control.Dispose()
    Write-Host 'Registration, reconfiguration, removal, preservation and negative controls passed.'
} finally {
    $root.Dispose()
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($base)
}

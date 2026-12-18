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
    schema=2;adapterInstanceId='ROOT\ISCSIPRT\0000';architecture='amd64';diskInstanceId='SCSI\Disk&Ven_Example&Prod_Lab\1&2&3'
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
    $adapter = $control.CreateSubKey($plan.adapterKey)
    $adapter.SetValue('ClassGUID','{4d36e97b-e325-11ce-bfc1-08002be10318}')
    $adapter.SetValue('Service','iScsiPrt')
    $adapter.SetValue('UpperFilters',[string[]]@('existing'),'MultiString')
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
    $adapter.SetValue('Service','storahci')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $adapter.SetValue('Service','iScsiPrt')
    $adapter.SetValue('UpperFilters','wrong type','String')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $adapter.SetValue('UpperFilters',[string[]]@('DeveIscsiBootLink'),'MultiString')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $adapter.SetValue('UpperFilters',[string[]]@('existing'),'MultiString')
    Require ((@(Get-DeviceFilters $disk) -join ',') -ceq 'partmgr,another')

    # Inject a failure after the second write. Restore both lists before
    # discarding the newly created service, including on Windows PowerShell.
    $realSet = (Get-Item Function:Set-DeviceFilters).ScriptBlock
    $script:failOnWrite = 2
    function Set-DeviceFilters($Device, $Filters) {
        & $realSet $Device $Filters
        $script:failOnWrite--
        if ($script:failOnWrite -eq 0) { throw 'Injected failure' }
    }
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    Require ($script:failOnWrite -eq -2)
    $before = Set-BootLinkRegistration $root $plan Inspect
    Require (!$before.ServicePresent -and ($before.UpperFilters -join ',') -ceq 'partmgr,another')
    Require (($before.AdapterUpperFilters -join ',') -ceq 'existing')

    foreach ($mode in 'Observe','Linked','Linked') {
        $plan = New-BootLinkPlan $profile $mode
        $result = Set-BootLinkRegistration $root $plan Install $hash
        Require ($result.ServicePresent -and $result.Mode -eq $plan.parameters.Mode)
        Require (($result.UpperFilters -join ',') -ceq 'partmgr,another,DeveIscsiBootLink')
        Require (($result.AdapterUpperFilters -join ',') -ceq 'existing,DeveIscsiBootLink')
        $paramKey = $control.OpenSubKey('Services\DeveIscsiBootLink\Parameters')
        Require ($paramKey.GetValue('AdapterInstanceId') -ieq $profile.adapterInstanceId)
        Require ($paramKey.GetValue('BootLinkSchema') -eq 2)
        $paramKey.Dispose()
        $service = $control.OpenSubKey('Services\DeveIscsiBootLink')
        Require ($service.GetValueKind('ImagePath') -eq 'ExpandString' -and $service.GetValue('Start') -eq 0)
        $service.Dispose()
    }
    Refuses { Set-BootLinkRegistration $root $plan Install ('1'*64) }
    $other = $control.CreateSubKey('Enum\ROOT\ISCSIPRT\0001')
    $other.SetValue('UpperFilters',[string[]]@('DeveIscsiBootLink'),'MultiString')
    Refuses { Set-BootLinkRegistration $root $plan Remove }
    $other.DeleteValue('UpperFilters')
    $other.Dispose()
    $paramKey = $control.OpenSubKey('Services\DeveIscsiBootLink\Parameters',$true)
    $paramKey.SetValue('AdapterInstanceId','ROOT\ISCSIPRT\0001')
    Refuses { Set-BootLinkRegistration $root $plan Remove }
    $paramKey.SetValue('AdapterInstanceId',$profile.adapterInstanceId)
    $paramKey.Dispose()
    $disk.SetValue('UpperFilters',[string[]]@('partmgr','DeveIscsiBootLink','another','later'),'MultiString')
    $adapter.SetValue('UpperFilters',[string[]]@('other','DeveIscsiBootLink','existing'),'MultiString')
    $script:failOnWrite = 1
    Refuses { Set-BootLinkRegistration $root $plan Remove }
    $partial = Set-BootLinkRegistration $root $plan Inspect
    Require ($partial.ServicePresent -and $partial.Mode -eq 0)
    Require ($partial.UpperFilters -contains 'DeveIscsiBootLink')
    Require ($partial.AdapterUpperFilters -notcontains 'DeveIscsiBootLink')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $result = Set-BootLinkRegistration $root $plan Remove
    Require (($result.AdapterUpperFilters -join ',') -ceq 'other,existing')
    Require (!$result.ServicePresent -and ($result.UpperFilters -join ',') -ceq 'partmgr,another,later')
    $adapter.DeleteValue('UpperFilters')
    # Both schema 1 variants may be removed with an exact recaptured profile.
    foreach ($legacyAdapter in $true,$false) {
        $null = Set-BootLinkRegistration $root $plan Install $hash
        $paramKey = $control.OpenSubKey('Services\DeveIscsiBootLink\Parameters',$true)
        $paramKey.SetValue('BootLinkSchema',1,'DWord')
        if (!$legacyAdapter) {
            $paramKey.DeleteValue('AdapterInstanceId')
            Refuses { Set-BootLinkRegistration $root $plan Remove }
            $adapter.DeleteValue('UpperFilters')
        }
        $paramKey.Dispose()
        Refuses { Set-BootLinkRegistration $root $plan Install $hash }
        $removed = Set-BootLinkRegistration $root $plan Remove
        Require (!$removed.ServicePresent -and !$removed.AdapterUpperFilters.Count)
    }
    $disk.DeleteValue('UpperFilters')
    $null = Set-BootLinkRegistration $root $plan Install $hash
    $null = Set-BootLinkRegistration $root $plan Remove
    Require ($disk.GetValueNames() -notcontains 'UpperFilters')
    $disk.SetValue('UpperFilters','wrong type','String')
    Refuses { Set-BootLinkRegistration $root $plan Install $hash }
    $adapter.Dispose()
    $disk.Dispose()
    $control.Dispose()
    Write-Host 'Registration, reconfiguration, removal, preservation and negative controls passed.'
} finally {
    $root.Dispose()
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($base)
}

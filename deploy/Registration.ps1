# The caller owns the root handle. Every opened child must be closed before hive unload.
function Get-DeviceFilters([Microsoft.Win32.RegistryKey]$Device) {
    if ($Device.GetValueNames() -contains 'UpperFilters') {
        if ($Device.GetValueKind('UpperFilters') -ne 'MultiString') { throw 'Refusing malformed UpperFilters.' }
        $Device.GetValue('UpperFilters')
    }
}

function Set-BootLinkRegistration {
    [CmdletBinding()]
    param(
        [Microsoft.Win32.RegistryKey]$System, $Plan,
        [ValidateSet('Inspect','Install','Remove')][string]$Action,
        [string]$BinaryHash
    )
    $write = $Action -ne 'Inspect'
    $select = $System.OpenSubKey('Select')
    if (!$select) { throw 'Missing SYSTEM\Select.' }
    try { $default = $select.GetValue('Default') } finally { $select.Dispose() }
    if ($default -isnot [int] -or $default -lt 1 -or $default -gt 999) { throw 'Invalid default control set.' }
    $controlName = 'ControlSet{0:D3}' -f $default
    $control = $System.OpenSubKey($controlName, $write)
    if (!$control) { throw "Cannot open $controlName" }
    $name = $Plan.serviceName
    $servicePath = "Services\$name"
    $disk = $nic = $service = $parameters = $driverKey = $null
    try {
        $disk = $control.OpenSubKey($Plan.diskKey, $write)
        if (!$disk -or $disk.GetValue('ClassGUID') -ine '{4d36e967-e325-11ce-bfc1-08002be10318}' -or
            $disk.GetValue('Service') -ine 'disk') { throw 'Selected disk is absent or not a disk device.' }
        $filters = @(Get-DeviceFilters $disk)
        $service = $control.OpenSubKey($servicePath, $write)
        $currentMode = $null
        if ($service) {
            $parameters = $service.OpenSubKey('Parameters', $write)
            if (!$parameters -or $parameters.GetValue('BootLinkSchema') -ne 1 -or
                $parameters.GetValue('DiskInstanceId') -ine $Plan.parameters.DiskInstanceId -or
                $parameters.GetValue('NicInstanceId') -ine $Plan.parameters.NicInstanceId -or
                $service.GetValue('ImagePath') -ine $Plan.service.ImagePath) {
                throw 'Foreign or incomplete registration. Inspect the snapshot before proceeding.'
            }
            $currentMode = $parameters.GetValue('Mode')
        } elseif ($filters -contains $name) {
            throw 'Filter exists without a matching service. Use offline recovery.'
        }
        if ($Action -eq 'Install') {
            if ($BinaryHash -notmatch '^[a-f0-9]{64}$') { throw 'Expected a driver SHA-256.' }
            if ($parameters -and $parameters.GetValue('BinarySHA256') -ine $BinaryHash) {
                throw 'Remove the old version before installing another.'
            }
            $nic = $control.OpenSubKey($Plan.nicKey)
            if (!$nic -or $nic.GetValue('ClassGUID') -ine '{4d36e972-e325-11ce-bfc1-08002be10318}') {
                throw 'Selected network adapter is absent or belongs to the wrong class.'
            }
            $driver = $nic.GetValue('Driver')
            if ($driver -notmatch '^\{4d36e972-e325-11ce-bfc1-08002be10318\}\\\d{4}$') {
                throw 'Cannot identify network driver key.'
            }
            $driverKey = $control.OpenSubKey("Control\Class\$driver")
            if (!$driverKey -or $driverKey.GetValue('ExcludeFromPagingPath',0) -ne 0 -or
                $nic.GetValue('ExcludeFromPagingPath',0) -ne 0) { throw 'Network driver missing or excluded from paging.' }
            $deviceParameters = $nic.OpenSubKey('Device Parameters')
            if ($deviceParameters) {
                try {
                    if ($deviceParameters.GetValue('ExcludeFromPagingPath',0) -ne 0) { throw 'Device excluded from paging.' }
                } finally { $deviceParameters.Dispose() }
            }
            if (!$service) {
                $service = $control.CreateSubKey($servicePath)
                $parameters = $service.CreateSubKey('Parameters')
            }
            # No attachment until the binary and the entire registration are durable.
            $parameters.SetValue('Mode', 0, 'DWord')
            foreach ($item in $Plan.service.GetEnumerator()) {
                $kind = if ($item.Key -eq 'ImagePath') { 'ExpandString' } elseif ($item.Value -is [int]) { 'DWord' } else { 'String' }
                $service.SetValue($item.Key, $item.Value, $kind)
            }
            $parameters.SetValue('BootLinkSchema', 1, 'DWord')
            $parameters.SetValue('BinarySHA256', $BinaryHash, 'String')
            foreach ($field in 'DiskInstanceId','NicInstanceId','NicInterface') {
                $parameters.SetValue($field, $Plan.parameters[$field], 'String')
            }
            $currentMode = $Plan.parameters.Mode
            $parameters.SetValue('Mode', $currentMode, 'DWord')
            $service.Flush()
            $disk.SetValue('UpperFilters', [string[]]@(Get-BootLinkFilters $filters $true), 'MultiString')
            $disk.Flush()
        } elseif ($Action -eq 'Remove' -and $service) {
            $parameters.SetValue('Mode', 0, 'DWord')
            $remaining = @(Get-BootLinkFilters $filters $false)
            if ($remaining.Count) { $disk.SetValue('UpperFilters', [string[]]$remaining, 'MultiString') }
            else { $disk.DeleteValue('UpperFilters', $false) }
            $disk.Flush()
            $parameters.Dispose()
            $parameters = $null
            $service.Dispose()
            $service = $null
            $control.DeleteSubKeyTree($servicePath)
            $control.Flush()
            $currentMode = $null
        }
        [pscustomobject]@{
            ControlSet=$controlName; Mode=$currentMode; UpperFilters=@(Get-DeviceFilters $disk)
            PreviousFilters=$filters; ServicePresent=($null -ne $service)
        }
    } finally {
        foreach ($key in $parameters,$service,$driverKey,$nic,$disk,$control) {
            if ($null -ne $key) { $key.Dispose() }
        }
    }
}

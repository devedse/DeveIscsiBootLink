# The caller owns the root handle. Close every child before unloading the hive.
function Get-DeviceFilters([Microsoft.Win32.RegistryKey]$Device) {
    if ($Device.GetValueNames() -contains 'UpperFilters') {
        if ($Device.GetValueKind('UpperFilters') -ne 'MultiString') { throw 'Refusing malformed UpperFilters.' }
        $Device.GetValue('UpperFilters')
    }
}

function Set-DeviceFilters([Microsoft.Win32.RegistryKey]$Device, [string[]]$Filters) {
    if ($Filters.Count) { $Device.SetValue('UpperFilters', $Filters, 'MultiString') }
    else { $Device.DeleteValue('UpperFilters', $false) }
    $Device.Flush()
    if ((@(Get-DeviceFilters $Device) -join [char]0) -cne ($Filters -join [char]0)) {
        throw "Filter verification failed on $($Device.Name)"
    }
}

function Assert-BootLinkNic($Control, $Plan) {
    $nic = $driverKey = $deviceParameters = $null
    try {
        $nic = $Control.OpenSubKey($Plan.nicKey)
        if (!$nic -or $nic.GetValue('ClassGUID') -ine '{4d36e972-e325-11ce-bfc1-08002be10318}') {
            throw 'Network adapter missing or wrong class.'
        }
        $driver = $nic.GetValue('Driver')
        if ($driver -notmatch '^\{4d36e972-e325-11ce-bfc1-08002be10318\}\\\d{4}$') {
            throw 'Cannot identify network driver key.'
        }
        $driverKey = $Control.OpenSubKey("Control\Class\$driver")
        $deviceParameters = $nic.OpenSubKey('Device Parameters')
        if (!$driverKey -or $driverKey.GetValue('ExcludeFromPagingPath',0) -ne 0 -or
            $nic.GetValue('ExcludeFromPagingPath',0) -ne 0 -or
            ($deviceParameters -and $deviceParameters.GetValue('ExcludeFromPagingPath',0) -ne 0)) {
            throw 'Network driver missing or excluded from paging.'
        }
    } finally {
        foreach ($key in $deviceParameters,$driverKey,$nic) { if ($key) { $key.Dispose() } }
    }
}

# Refuse to leave an earlier attachment dangling even if a stale profile or
# partially upgraded service omitted the adapter ID.
function Assert-NoOtherBootLinkAdapter($Control, $Plan) {
    $root = $Control.OpenSubKey('Enum\ROOT\ISCSIPRT')
    if (!$root) { throw 'Missing iSCSI adapter enumeration.' }
    try {
        foreach ($instance in $root.GetSubKeyNames()) {
            if ("ROOT\ISCSIPRT\$instance" -ieq $Plan.parameters.AdapterInstanceId) { continue }
            $other = $root.OpenSubKey($instance)
            try {
                if (@(Get-DeviceFilters $other) -contains $Plan.serviceName) {
                    throw 'Unexpected BootLink filter on another adapter. Inspect the snapshot.'
                }
            } finally { if ($other) { $other.Dispose() } }
        }
    } finally { $root.Dispose() }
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
    $disk = $adapter = $service = $parameters = $null
    try {
        $disk = $control.OpenSubKey($Plan.diskKey, $write)
        $adapter = $control.OpenSubKey($Plan.adapterKey, $write)
        if (!$disk -or $disk.GetValue('ClassGUID') -ine '{4d36e967-e325-11ce-bfc1-08002be10318}' -or
            $disk.GetValue('Service') -ine 'disk') { throw 'Selected disk is absent or not a disk device.' }
        if (!$adapter -or $adapter.GetValue('ClassGUID') -ine '{4d36e97b-e325-11ce-bfc1-08002be10318}' -or
            $adapter.GetValue('Service') -ine 'iScsiPrt') { throw 'Missing or invalid Microsoft iSCSI adapter.' }
        $filters = @(Get-DeviceFilters $disk)
        $adapterFilters = @(Get-DeviceFilters $adapter)
        Assert-NoOtherBootLinkAdapter $control $Plan
        $service = $control.OpenSubKey($servicePath, $write)
        $currentMode = $schema = $null
        if ($service) {
            $parameters = $service.OpenSubKey('Parameters', $write)
            if (!$parameters -or $parameters.GetValue('DiskInstanceId') -ine $Plan.parameters.DiskInstanceId -or
                $parameters.GetValue('NicInstanceId') -ine $Plan.parameters.NicInstanceId -or
                $service.GetValue('ImagePath') -ine $Plan.service.ImagePath -or $service.GetValue('Type') -ne 1) {
                throw 'Foreign or incomplete registration. Inspect the snapshot before proceeding.'
            }
            $schema = $parameters.GetValue('BootLinkSchema')
            $storedAdapter = $parameters.GetValue('AdapterInstanceId')
            # Schema 1 includes disk-only installs and the dual-filter experiment.
            $legacyDiskOnly = $schema -eq 1 -and $null -eq $storedAdapter -and $adapterFilters -notcontains $name
            if ($schema -notin 1,2 -or (!$legacyDiskOnly -and $storedAdapter -ine $Plan.parameters.AdapterInstanceId)) {
                throw 'Missing or conflicting adapter registration. Refusing to edit either filter.'
            }
            $currentMode = $parameters.GetValue('Mode')
        } elseif ($filters -contains $name -or $adapterFilters -contains $name) {
            throw 'Filter exists without a matching service. Use offline recovery.'
        }

        if ($Action -eq 'Install') {
            if ($BinaryHash -notmatch '^[a-f0-9]{64}$') { throw 'Expected a driver SHA-256.' }
            Assert-BootLinkNic $control $Plan
            if ($service) {
                if ($schema -ne 2 -or $parameters.GetValue('BinarySHA256') -ine $BinaryHash -or
                    $parameters.GetValue('NicInterface') -ine $Plan.parameters.NicInterface -or
                    $service.GetValue('Start') -ne 0 -or $service.GetValue('Group') -ine 'PnP Filter' -or
                    @($filters | Where-Object { $_ -ieq $name }).Count -ne 1 -or
                    @($adapterFilters | Where-Object { $_ -ieq $name }).Count -ne 1) {
                    throw 'Existing registration differs or is incomplete. Remove it before installing.'
                }
                $parameters.SetValue('Mode', $Plan.parameters.Mode, 'DWord')
                $parameters.Flush()
            } else {
                $service = $control.CreateSubKey($servicePath)
                try {
                    $parameters = $service.CreateSubKey('Parameters')
                    $parameters.SetValue('Mode', 0, 'DWord')
                    foreach ($item in $Plan.service.GetEnumerator()) {
                        $kind = if ($item.Key -eq 'ImagePath') { 'ExpandString' } elseif ($item.Value -is [int]) { 'DWord' } else { 'String' }
                        $service.SetValue($item.Key, $item.Value, $kind)
                    }
                    $parameters.SetValue('BootLinkSchema', 2, 'DWord')
                    $parameters.SetValue('BinarySHA256', $BinaryHash, 'String')
                    foreach ($field in 'DiskInstanceId','AdapterInstanceId','NicInstanceId','NicInterface') {
                        $parameters.SetValue($field, $Plan.parameters[$field], 'String')
                    }
                    $service.Flush()
                    Set-DeviceFilters $disk @(Get-BootLinkFilters $filters $true)
                    Set-DeviceFilters $adapter @(Get-BootLinkFilters $adapterFilters $true)
                    $parameters.SetValue('Mode', $Plan.parameters.Mode, 'DWord')
                    $parameters.Flush()
                } catch {
                    # Delete a newly created service only after BOTH restorations
                    # succeeded. On rollback failure retain the service and SYS.
                    if ($parameters) {
                        $parameters.SetValue('Mode', 0, 'DWord')
                        $parameters.Flush()
                    }
                    Set-DeviceFilters $adapter $adapterFilters
                    Set-DeviceFilters $disk $filters
                    if ($parameters) { $parameters.Dispose(); $parameters = $null }
                    $service.Dispose()
                    $service = $null
                    $control.DeleteSubKeyTree($servicePath)
                    $control.Flush()
                    throw
                }
            }
            $currentMode = $Plan.parameters.Mode
            $schema = 2
        } elseif ($Action -eq 'Remove' -and $service) {
            $parameters.SetValue('Mode', 0, 'DWord')
            $parameters.Flush()
            # A failed detach leaves a disabled, retryable service in place.
            Set-DeviceFilters $adapter @(Get-BootLinkFilters $adapterFilters $false)
            Set-DeviceFilters $disk @(Get-BootLinkFilters $filters $false)
            $parameters.Dispose()
            $parameters = $null
            $service.Dispose()
            $service = $null
            $control.DeleteSubKeyTree($servicePath)
            $control.Flush()
            $currentMode = $schema = $null
        }
        [pscustomobject]@{
            ControlSet=$controlName; Mode=$currentMode; BootLinkSchema=$schema
            UpperFilters=@(Get-DeviceFilters $disk); AdapterUpperFilters=@(Get-DeviceFilters $adapter)
            PreviousFilters=$filters; PreviousAdapterFilters=$adapterFilters; ServicePresent=($null -ne $service)
        }
    } finally {
        foreach ($key in $parameters,$service,$adapter,$disk,$control) {
            if ($key) { $key.Dispose() }
        }
    }
}

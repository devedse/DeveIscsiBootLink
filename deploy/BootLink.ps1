# Pure registration plan, shared by the Windows offline installer and contract tests.
function Assert-BootLinkProfile($Profile) {
    if ($Profile.schema -ne 1 -or $Profile.architecture -ne 'amd64') { throw 'Expected an x64 schema 1 profile.' }
    foreach ($field in 'diskInstanceId','nicInstanceId') {
        $id = $Profile.$field
        if ($id -isnot [string] -or $id.Length -gt 200 -or
            $id -notmatch '^[A-Za-z0-9_]+\\[A-Za-z0-9_&.+-]+\\[A-Za-z0-9_&.+-]+$' -or
            $id -match '[\x00-\x1f]' -or $id.Split('\') -contains '..' -or $id.Split('\') -contains '.') {
            throw "Invalid $field"
        }
    }
    if ($Profile.diskInstanceId -notmatch '^SCSI\\Disk' -or $Profile.nicInstanceId -notmatch '^USB\\VID_') {
        throw 'Expected an iSCSI SCSI disk and USB NIC pair.'
    }
    $path = $Profile.nicInterface
    if ($path -isnot [string] -or !$path.StartsWith('\??\') -or $path.Length -le 4 -or
        $path.Length -gt 1023 -or $path -match '[\x00-\x1f]') { throw 'Invalid kernel NET interface name.' }
}

function New-BootLinkPlan($Profile, [string]$Mode) {
    Assert-BootLinkProfile $Profile
    $modes = @{Observe=1; Linked=2; BootPaging=3}
    if (!$modes.ContainsKey($Mode)) { throw "Unknown mode $Mode" }
    $name = 'DeveIscsiBootLink'
    [ordered]@{
        schema=1
        serviceName=$name
        service=[ordered]@{
            Type=1; Start=0; ErrorControl=1; Group='PnP Filter'
            ImagePath="System32\drivers\$name.sys"
            DisplayName='Deve iSCSI Boot Link'
        }
        parameters=[ordered]@{
            DiskInstanceId=$Profile.diskInstanceId; NicInstanceId=$Profile.nicInstanceId
            NicInterface=$Profile.nicInterface; Mode=$modes[$Mode]
        }
        diskKey="Enum\$($Profile.diskInstanceId)"
        nicKey="Enum\$($Profile.nicInstanceId)"
        filter=[ordered]@{name='UpperFilters';kind='MultiString';operation='appendUnique';value=$name}
    }
}

function Get-BootLinkFilters([string[]]$Existing,[bool]$Enable) {
    $values = @($Existing | Where-Object { $_ -and $_ -ine 'DeveIscsiBootLink' })
    if ($Enable) { $values += 'DeveIscsiBootLink' }
    $values
}

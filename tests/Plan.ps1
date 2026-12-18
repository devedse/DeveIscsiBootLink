$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../deploy/BootLink.ps1"
function Check([bool]$Expected) { if (!$Expected) { throw "Assertion failed at $($MyInvocation.ScriptLineNumber)" } }
$profile = @{
    schema=2;adapterInstanceId='ROOT\ISCSIPRT\0000';architecture='amd64';diskInstanceId='SCSI\Disk&Ven_Example&Prod_Lab\1&2&3'
    nicInstanceId='USB\VID_1234&PID_0001\Example';nicInterface='\??\Example'
}
foreach ($mode in 'Observe','Linked') {
    $plan = New-BootLinkPlan ($profile | ConvertTo-Json | ConvertFrom-Json) $mode
    Check ($plan.parameters.Mode -eq @{Observe=1;Linked=2}[$mode])
    Check ($plan.diskKey -eq "Enum\$($profile.diskInstanceId)")
    Check ($plan.adapterKey -eq "Enum\$($profile.adapterInstanceId)")
    Check ($plan.parameters.AdapterInstanceId -eq $profile.adapterInstanceId)
    Check ($plan.filter.name -eq 'UpperFilters')
}
foreach ($pair in @(@('diskInstanceId','SCSI\..\Other'),@('nicInstanceId','PCI\VEN_1234\ABC'),
    @('nicInterface','\Device\Harddisk0'),@('nicInstanceId','USB\VID_1\abc\extra'),
    @('schema',1),@('adapterInstanceId','ROOT\OTHER\0000'),@('adapterInstanceId','ROOT\ISCSIPRT\..\0000'),
    @('adapterInstanceId','ROOT\ISCSIPRT\*'),@('adapterInstanceId',''),@('nicInstanceId','USB\VID_1\..'),@('nicInterface',('\??\' + 'a'*1020)))) {
    $bad=$profile.Clone()
    $bad[$pair[0]]=$pair[1]
    $failed=$false
    try { Assert-BootLinkProfile $bad } catch { $failed=$true }
    Check $failed
}
$failed=$false
try { $null = New-BootLinkPlan $profile BootPaging } catch { $failed=$true }
Check $failed
$filters = @('other1','other2')
$enabled = @(Get-BootLinkFilters $filters $true)
Check (($enabled -join ',') -ceq 'other1,other2,DeveIscsiBootLink')
Check (((Get-BootLinkFilters $enabled $true) -join ',') -ceq ($enabled -join ','))
Check (((Get-BootLinkFilters $enabled $false) -join ',') -ceq ($filters -join ','))
Check (@(Get-BootLinkFilters @('DEVEISCSIBOOTLINK') $false).Count -eq 0)
Get-ChildItem "$PSScriptRoot/.." -Recurse -Filter *.ps1 | Where-Object FullName -NotMatch '[\\/]\.packages[\\/]' | ForEach-Object {
    $errors=$null
    [void][Management.Automation.Language.Parser]::ParseFile($_.FullName,[ref]$null,[ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
}
Write-Host 'Plan, invalid inputs, filter preservation and script parsing passed.'

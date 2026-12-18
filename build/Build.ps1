#Requires -Version 7
[CmdletBinding()]
param(
    [ValidateSet('Debug','Release')][string]$Configuration = 'Release',
    [version]$Version = '0.1.0.0',
    [switch]$Lab
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows) { throw 'The Windows WDK build requires a Windows host.' }
if ($Version.Revision -lt 0 -or ($Version.ToString().Split('.') | Where-Object { [int]$_ -gt 65535 })) {
    throw 'Expected a four-part driver version, each part 0 through 65535.'
}
$root = Split-Path $PSScriptRoot -Parent
$name = 'DeveIscsiBootLink'
$kit = '10.0.28000.0'
$wdk = "$root/.packages/Microsoft.Windows.WDK.x64.10.0.28000.3231/c"
$sdk = "$root/.packages/Microsoft.Windows.SDK.CPP.10.0.28000.3231/c"
$inf2cat = "$wdk/bin/$kit/x86/Inf2Cat.exe"
$targets = '10_GE_X64,10_25H2_X64'
$label = "$name-$Version-x64"
$work = "$root/artifacts/work/$Configuration/$([guid]::NewGuid().ToString('N'))"
$release = "$root/artifacts/out/$Configuration/$Version"
function Invoke-Tool([string]$Tool, [string[]]$Arguments) {
    & $Tool @Arguments
    if ($LASTEXITCODE) { throw "$Tool failed ($LASTEXITCODE)" }
}
function Get-Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function New-Catalog([string]$Folder) {
    Invoke-Tool $inf2cat @("/driver:$Folder","/os:$targets")
    if (!(Get-Item "$Folder/$name.cat").Length) { throw 'Missing or empty catalog' }
}

& "$PSScriptRoot/Restore-Toolchain.ps1"
$vs = & "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe" -latest -products '*' -version '[18.0,19.0)' -property installationPath
if (!$vs) { throw 'Install Visual Studio 2026 with C++ desktop tools and Windows Driver Kit.' }
$msbuild = "$vs/MSBuild/Current/Bin/MSBuild.exe"
$commit = git -C $root rev-parse HEAD
if ($LASTEXITCODE) { throw 'Cannot determine source revision.' }
$folder = "$work/$name"
New-Item $folder -ItemType Directory -Force | Out-Null
if (Test-Path $release) { throw "Output already exists. Move it before rebuilding this version: $release" }
New-Item $release -ItemType Directory -Force | Out-Null
$buildPath = $env:Path
Remove-Item Env:Path,Env:PATH -ErrorAction SilentlyContinue
$env:Path = $buildPath
Invoke-Tool $msbuild @("$root/driver/$name.vcxproj",'/m','/t:Rebuild',"/p:Configuration=$Configuration",'/p:Platform=x64',"/p:BuildVersion=$Version")
Copy-Item "$root/artifacts/driver/$Configuration/$name.sys", "$root/artifacts/driver/$Configuration/$name.pdb", "$root/driver/$name.inf" $folder
& "$PSScriptRoot/Test-DriverSymbols.ps1" -Driver "$folder/$name.sys" -Symbols "$folder/$name.pdb"
if ((Get-Item "$folder/$name.sys").VersionInfo.FileVersion -ne $Version.ToString()) { throw 'Version resource mismatch.' }
if ((Get-AuthenticodeSignature "$folder/$name.sys").SignerCertificate) { throw 'Expected an unsigned input.' }
$date = [DateTime]::UtcNow.ToString('MM/dd/yyyy',[cultureinfo]::InvariantCulture)
Invoke-Tool "$wdk/bin/$kit/x64/stampinf.exe" @('-f',"$folder/$name.inf",'-d',$date,'-v',$Version.ToString())
$line = Select-String -LiteralPath "$folder/$name.inf" -Pattern '^\s*DriverVer\s*=\s*(.+?)\s*$'
if (($line.Matches[0].Groups[1].Value -replace '\s','') -ne "$date,$Version") { throw 'Stamped DriverVer mismatch.' }
Invoke-Tool "$wdk/tools/$kit/x64/infverif.exe" @('/h','/v',"$folder/$name.inf")
New-Catalog $folder
Compress-Archive -Path $folder -DestinationPath "$release/$label-$Configuration-unsigned.zip"
if ($Configuration -eq 'Release') {
    Push-Location $work
    try {
        Invoke-Tool makecab.exe @('/F',"$PSScriptRoot/Drivers.ddf")
        $cab = "$label-attestation-unsigned.cab"
        Move-Item 'output/Drivers.cab' "$release/$cab"
        Invoke-Tool 7z.exe @('x',"$release/$cab","-o$work/verify")
        if (@(Get-ChildItem "$work/verify" -Recurse -File).Count -ne 4) { throw 'Unexpected CAB layout' }
        $files = foreach ($ext in 'inf','sys','cat','pdb') {
            $file = "$name/$name.$ext"
            if ((Get-Sha $file) -ne (Get-Sha "$work/verify/$file")) { throw "CAB mismatch: $file" }
            [ordered]@{path=$file; sha256=Get-Sha $file}
        }
        [ordered]@{
            version=$Version.ToString(); commit=$commit; cab=$cab; cabSha256=Get-Sha "$release/$cab"
            wdk='10.0.28000.3231'; msbuild=(Get-Item $msbuild).VersionInfo.ProductVersion
            targets=$targets; files=@($files)
        } | ConvertTo-Json -Depth 4 | Set-Content "$release/$label-attestation-unsigned.json" -Encoding utf8
    } finally { Pop-Location }
    if ($Lab) {
        & "$PSScriptRoot/Sign-Lab.ps1" -InputDirectory $folder -OutputDirectory $release -Version $Version
    }
}
Get-ChildItem $release -File | Sort-Object Name | ForEach-Object {
    "$(Get-Sha $_.FullName)  $($_.Name)"
} | Set-Content "$work/SHA256SUMS.txt" -Encoding ascii
Move-Item "$work/SHA256SUMS.txt" $release

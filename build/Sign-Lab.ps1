#Requires -Version 7
[CmdletBinding()]
param([Parameter(Mandatory)][string]$InputDirectory,
      [Parameter(Mandatory)][string]$OutputDirectory,
      [Parameter(Mandatory)][version]$Version)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/SignatureChecks.ps1"
$root = Split-Path $PSScriptRoot -Parent
$wdk = "$root/.packages/Microsoft.Windows.WDK.x64.10.0.28000.3231/c/bin/10.0.28000.0"
$signTool = "$root/.packages/Microsoft.Windows.SDK.CPP.10.0.28000.3231/c/bin/10.0.28000.0/x64/signtool.exe"
$name = 'DeveIscsiBootLink'
$lab = Join-Path (Split-Path $InputDirectory -Parent) 'lab'
$driver = "$lab/driver"
New-Item $driver -ItemType Directory | Out-Null
Copy-Item "$InputDirectory/$name.sys", "$InputDirectory/$name.inf", "$InputDirectory/$name.pdb" $driver
$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=DeveIscsiBootLink disposable lab $([guid]::NewGuid())" `
    -CertStoreLocation Cert:\CurrentUser\My -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 `
    -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddMonths(6)
try {
    Export-Certificate -Cert $cert -FilePath "$lab/Lab.cer" | Out-Null
    foreach ($ext in 'sys','cat') {
        if ($ext -eq 'cat') {
            & "$wdk/x86/Inf2Cat.exe" "/driver:$driver" '/os:10_GE_X64,10_25H2_X64'
            if ($LASTEXITCODE) { throw 'Inf2Cat failed after signing.' }
        }
        $file = "$driver/$name.$ext"
        & $signTool sign /fd SHA256 /s My /sha1 $cert.Thumbprint $file
        if ($LASTEXITCODE) { throw "Lab signing failed on $file" }
        $sig = Get-AuthenticodeSignature -LiteralPath $file
        if (!$sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $cert.Thumbprint -or
            $sig.Status -notin 'Valid','NotTrusted','UnknownError') { throw "Lab signature mismatch: $file" }
    }
    Assert-SignedImage "$InputDirectory/$name.sys" "$driver/$name.sys"
    foreach ($ext in 'sys','inf') {
        if (!(Test-BuildCatalogMember "$driver/$name.cat" "$driver/$name.$ext")) { throw "Missing $ext in catalog." }
    }
    & "$PSScriptRoot/Package.ps1" -Stage $lab -OutputDirectory $OutputDirectory -Version $Version -Kind Lab -Thumbprint $cert.Thumbprint
} finally {
    Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($cert.Thumbprint)" -DeleteKey -Force
}

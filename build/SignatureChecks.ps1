# PE digest and catalog checks adapted from devedse/QueueCache (MIT, see LICENSE).
function Get-PeLayout([byte[]]$Image)
{
    $invalid = 'Not a well-formed PE image.'
    if ($Image.Length -lt 64 -or $Image[0] -ne 0x4D -or $Image[1] -ne 0x5A)
    {
        throw $invalid
    }
    $pe = [long][BitConverter]::ToInt32($Image, 0x3C)
    if ($pe -lt 64 -or $pe + 24 -gt $Image.Length -or [BitConverter]::ToUInt32($Image, [int]$pe) -ne 0x4550)
    {
        throw $invalid
    }
    $sections = [long][BitConverter]::ToUInt16($Image, [int]$pe + 6)
    $optionalSize = [long][BitConverter]::ToUInt16($Image, [int]$pe + 20)
    $optional = $pe + 24
    if ($optional + 2 -gt $Image.Length)
    {
        throw $invalid
    }
    $magic = [BitConverter]::ToUInt16($Image, [int]$optional)
    $directories = if ($magic -eq 0x20B) { 112 } elseif ($magic -eq 0x10B) { 96 } else { 0 }
    if (-not $directories -or $optionalSize -lt $directories + 5 * 8 -or $optional + $optionalSize -gt $Image.Length -or
        [BitConverter]::ToUInt32($Image, [int]($optional + $directories - 4)) -lt 5)
    {
        throw $invalid
    }
    $checksum = $optional + 64
    $entry = $optional + $directories + 4 * 8
    $certificateOffset = [long][BitConverter]::ToUInt32($Image, [int]$entry)
    $certificateSize = [long][BitConverter]::ToUInt32($Image, [int]$entry + 4)
    $headers = [long][BitConverter]::ToUInt32($Image, [int]$optional + 60)
    $table = $optional + $optionalSize
    if ($headers -gt $Image.Length -or $headers -lt $table + 40 * $sections)
    {
        throw $invalid
    }
    $end = [long]$Image.Length
    if ($certificateSize)
    {
        if ($certificateOffset + $certificateSize -ne $Image.Length -or $certificateOffset -lt $headers)
        {
            throw 'The certificate table of the PE image is not at its end.'
        }
        $end = $certificateOffset
    }
    elseif ($certificateOffset)
    {
        throw $invalid
    }
    $ranges = [Collections.Generic.List[object]]::new()
    $ranges.Add(@(0, $checksum))
    $ranges.Add(@(($checksum + 4), ($entry - $checksum - 4)))
    $ranges.Add(@(($entry + 8), ($headers - $entry - 8)))
    $raw = @(for ($index = 0; $index -lt $sections; $index++)
        {
            $header = [int]($table + 40 * $index)
            [pscustomobject]@{ Size = [long][BitConverter]::ToUInt32($Image, $header + 16); Offset = [long][BitConverter]::ToUInt32($Image, $header + 20) }
        })
    $hashed = $headers
    foreach ($section in @($raw | Where-Object { $_.Size } | Sort-Object Offset))
    {
        if ($section.Offset + $section.Size -gt $end)
        {
            throw $invalid
        }
        $ranges.Add(@($section.Offset, $section.Size))
        $hashed += $section.Size
    }
    # Whatever follows the sections, without the certificate table.
    if ($end -gt $hashed)
    {
        $ranges.Add(@($hashed, ($end - $hashed)))
    }
    return [pscustomobject]@{ Ranges = $ranges; CertificateOffset = $certificateOffset; CertificateSize = $certificateSize }
}
function New-DigestAlgorithm([string]$Algorithm)
{
    if ($Algorithm -ceq 'SHA256') { return [Security.Cryptography.SHA256]::Create() }
    if ($Algorithm -ceq 'SHA1') { return [Security.Cryptography.SHA1]::Create() }
    throw "Unsupported digest $Algorithm."
}
function Get-PeImageDigest([byte[]]$Image, [string]$Algorithm = 'SHA256')
{
    $layout = Get-PeLayout $Image
    $digest = New-DigestAlgorithm $Algorithm
    try
    {
        foreach ($range in $layout.Ranges)
        {
            if ($range[1] -gt 0)
            {
                $null = $digest.TransformBlock($Image, [int]$range[0], [int]$range[1], $null, 0)
            }
        }
        $null = $digest.TransformFinalBlock([byte[]]::new(0), 0, 0)
        return , $digest.Hash
    }
    finally
    {
        $digest.Dispose()
    }
}
# A signed driver must be the submitted (unsigned) driver with an embedded signature added and nothing else
# changed: the same Authenticode digest, which leaves out only the checksum, the certificate table and its
# directory entry. SignTool first pads an image to a multiple of 8 bytes with zeros, included in the signed digest.
function Assert-SignedImage([string]$Submitted, [string]$Signed)
{
    $original = [IO.File]::ReadAllBytes($Submitted)
    $image = [IO.File]::ReadAllBytes($Signed)
    if ((Get-PeLayout $original).CertificateSize)
    {
        throw "$Submitted is already signed; expected the unsigned submitted driver."
    }
    if (-not (Get-PeLayout $image).CertificateSize)
    {
        throw "$Signed has no embedded signature."
    }
    $digest = [BitConverter]::ToString((Get-PeImageDigest $image))
    $padded = $original
    if ($original.Length % 8)
    {
        $padded = [byte[]]::new($original.Length + 8 - $original.Length % 8)
        [Array]::Copy($original, $padded, $original.Length)
    }
    if ($digest -cne [BitConverter]::ToString((Get-PeImageDigest $original)) -and $digest -cne [BitConverter]::ToString((Get-PeImageDigest $padded)))
    {
        throw "$Signed is not $Submitted with a signature added: its code, data or headers differ."
    }
}

# Only for the unsigned CAB and Lab build checks. Look up an actual Inf2Cat
# member by its reference tag. This does not authenticate the catalog.
function Test-BuildCatalogMember([string]$Catalog, [string]$Path)
{
    if (-not ('BootLinkBuildCatalog' -as [type]))
    {
        $name = [Reflection.AssemblyName]::new('BootLinkBuildCatalog')
        $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($name, 'Run')
        $type = $assembly.DefineDynamicModule($name.Name).DefineType($name.Name, 'Public, Abstract, Sealed')
        $declare = {
            param([string]$Function, [type]$Result, [type[]]$Parameters)
            $method = $type.DefinePInvokeMethod($Function, 'wintrust.dll', 'Public, Static, PinvokeImpl', 'Standard',
                $Result, $Parameters, 'Winapi', 'Unicode')
            $method.SetImplementationFlags('PreserveSig')
        }
        & $declare 'CryptCATOpen' ([IntPtr]) @([string], [uint32], [IntPtr], [uint32], [uint32])
        & $declare 'CryptCATGetMemberInfo' ([IntPtr]) @([IntPtr], [string])
        & $declare 'CryptCATClose' ([bool]) @([IntPtr])
        $null = $type.CreateType()
    }
    # CRYPTCAT_OPEN_EXISTING. Never create or register a catalog.
    $handle = [BootLinkBuildCatalog]::CryptCATOpen($Catalog, 4, [IntPtr]::Zero, 0, 0)
    if ($handle -eq [IntPtr]::new(-1) -or $handle -eq [IntPtr]::Zero) { return $false }
    try
    {
        foreach ($algorithm in 'SHA256', 'SHA1')
        {
            if ($Path -like '*.sys')
            {
                $tag = [BitConverter]::ToString((Get-PeImageDigest ([IO.File]::ReadAllBytes($Path)) $algorithm)).Replace('-', '')
            }
            else
            {
                $tag = (Get-FileHash -LiteralPath $Path -Algorithm $algorithm).Hash
            }
            if ([BootLinkBuildCatalog]::CryptCATGetMemberInfo($handle, $tag) -ne [IntPtr]::Zero) { return $true }
        }
        return $false
    }
    finally
    {
        $null = [BootLinkBuildCatalog]::CryptCATClose($handle)
    }
}

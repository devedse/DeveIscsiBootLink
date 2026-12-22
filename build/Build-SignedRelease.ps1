#Requires -Version 7
# Builds the signed Stable release: the newest Microsoft-signed driver set committed under signed-drivers/ (the zip
# Partner Center returned, unchanged, in a folder named after the driver's version), checked against the unsigned
# submission CI built for that version. The checks and the Microsoft package come from build/Import-Signed.ps1;
# this script finds the set and the submission, stops early with a readable summary when the driver sources moved on,
# and collects the result for the release job.
# It holds no key and signs, submits and publishes nothing. CI runs it on master (.github/workflows), and it runs the
# same way by hand on Windows with PowerShell 7, 7-Zip, the GitHub CLI and a clean full-history checkout.
# The Stable release gets the driver's own version (driver 1.0.1.0, built as 1.0.1-beta, is released as 1.0.1), and each
# driver version is released once.
# Writes artifacts/signed-release/<BuildVersion>/; with GITHUB_OUTPUT set, also its outputs for the release job.
[CmdletBinding()]
param(
    # The version of this build. Only names the replacement CAB when the signed driver is outdated.
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+\.\d+$')][string]$BuildVersion,
    # Where the submission is looked up (owner/name). The GitHub CLI reads its token from GH_TOKEN.
    [string]$Repository = $env:GITHUB_REPOSITORY
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path $PSScriptRoot -Parent
$name = 'DeveIscsiBootLink'
# Must match the inputs build/Import-Signed.ps1 compares with the submission commit.
$driverInputs = @('driver', 'build/Build.ps1', 'build/packages.config', 'build/Drivers.ddf')

# The newest set: signed-drivers/<four-part driver version>/ holding the one zip Partner Center returned (notes in
# .md files beside it are allowed). Any other folder there is a mistake worth stopping for.
function Get-SignedDriverSet([string]$Directory)
{
    if (-not (Test-Path -LiteralPath $Directory -PathType Container))
    {
        throw "There is no $Directory folder."
    }
    $folders = @(Get-ChildItem -LiteralPath $Directory -Directory -Force)
    # Written exactly as [version] writes it, so 1.0.01.0 and 1.0.1.0 cannot both exist.
    $misnamed = @($folders | Where-Object { $_.Name -notmatch '^\d+\.\d+\.\d+\.\d+$' -or ([version]$_.Name).ToString() -cne $_.Name })
    if ($misnamed.Count)
    {
        throw "signed-drivers/ may only hold folders named after a four-part driver version; found $(@($misnamed.Name) -join ', ')."
    }
    if (-not $folders.Count)
    {
        throw 'signed-drivers/ holds no signed driver set. Add signed-drivers/<driver version>/ with the zip Partner Center returned (signed-drivers/README.md).'
    }
    $set = $folders | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
    $entries = @(Get-ChildItem -LiteralPath $set.FullName -Force)
    $zips = @($entries | Where-Object { -not $_.PSIsContainer -and $_.Extension -ieq '.zip' })
    $other = @($entries | Where-Object { $_.PSIsContainer -or $_.Extension -notin @('.zip', '.md') })
    if ($zips.Count -ne 1 -or $other.Count)
    {
        throw "signed-drivers/$($set.Name)/ must hold exactly the zip Partner Center returned (and optionally .md notes); it holds $(@($entries.Name) -join ', ')."
    }
    return [pscustomobject]@{ Version = $set.Name; Zip = $zips[0].FullName }
}

# The short form of a driver version, used for tags and release names: 1.0.1 for 1.0.1.0. A re-run build keeps all four parts.
function Get-ReleaseTag([string]$Version)
{
    $parsed = [version]$Version
    if ($parsed.Revision -eq 0) { return $parsed.ToString(3) }
    return $parsed.ToString()
}

# The submission CI built for this driver: the CAB and its manifest, from a release of that build (release assets
# do not expire), or else from the Actions artifact of the run (kept for 90 days). Returns the manifest path; the CAB
# sits beside it, where Import-Signed.ps1 expects it.
function Get-Submission([string]$Version, [string]$Repository, [string]$Destination)
{
    $label = "$name-$Version-x64-attestation-unsigned"
    $manifest = Join-Path $Destination "$label.json"
    $cab = Join-Path $Destination "$label.cab"
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $forms = @($Version, (Get-ReleaseTag $Version)) | Select-Object -Unique
    $tags = @(& gh release list -R $Repository --limit 1000 --json tagName --jq '.[].tagName' | Where-Object {
            $tag = $_
            @($forms | Where-Object { $tag -ceq $_ -or $tag.StartsWith("$_-", [StringComparison]::Ordinal) }).Count })
    if ($LASTEXITCODE)
    {
        throw "Cannot list the releases of $Repository (gh exit $LASTEXITCODE)."
    }
    foreach ($tag in $tags)
    {
        & gh release download $tag -R $Repository -D $Destination --clobber --pattern "$label.cab" --pattern "$label.json" 2>$null
        if (-not $LASTEXITCODE -and (Test-Path -LiteralPath $cab) -and (Test-Path -LiteralPath $manifest))
        {
            Write-Host "Submission $label from release $tag."
            return $manifest
        }
    }
    $artifactName = "$name-attestation-$Version-unsigned"
    $artifacts = & gh api "repos/$Repository/actions/artifacts?name=$artifactName&per_page=100" | ConvertFrom-Json
    if ($LASTEXITCODE)
    {
        throw "Cannot list the Actions artifacts of $Repository (gh exit $LASTEXITCODE)."
    }
    $artifact = @($artifacts.artifacts | Where-Object { -not $_.expired } | Sort-Object created_at -Descending) | Select-Object -First 1
    if ($artifact)
    {
        & gh run download $artifact.workflow_run.id -R $Repository -n $artifactName -D $Destination
        if (-not $LASTEXITCODE -and (Test-Path -LiteralPath $cab) -and (Test-Path -LiteralPath $manifest))
        {
            Write-Host "Submission $label from the Actions run $($artifact.workflow_run.id)."
            return $manifest
        }
    }
    throw "Cannot find the submission $label of the signed driver: no release asset and no unexpired Actions artifact. The CAB and its manifest are needed to prove the returned driver is what CI built."
}

function Write-Report([string]$Title, [string[]]$Lines, [switch]$Failed)
{
    if ($env:GITHUB_STEP_SUMMARY)
    {
        @("## $Title", '') + $Lines | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8
    }
    if ($Failed -and $env:GITHUB_ACTIONS -eq 'true')
    {
        # Keep paths and external error details in the summary, outside the workflow command.
        Write-Host "::error title=$($Title)::$($Lines[0])"
    }
}

try
{
    $set = Get-SignedDriverSet (Join-Path $root 'signed-drivers')
}
catch
{
    Write-Report 'Signed driver set unavailable' @(
        'Stable release blocked. Check the version folders and ZIP files in signed-drivers/.',
        '', 'See signed-drivers/README.md for the required layout.'
    ) -Failed
    throw
}
Write-Host "Signed driver set: signed-drivers/$($set.Version)/$(Split-Path $set.Zip -Leaf)"
$releaseTag = Get-ReleaseTag $set.Version
# The release job would overwrite the files of an existing release, so stop here instead.
$published = @(& gh release list -R $Repository --limit 1000 --json tagName --jq '.[].tagName')
if ($LASTEXITCODE)
{
    throw "Cannot list the releases of $Repository (gh exit $LASTEXITCODE)."
}
if ($published -ccontains $releaseTag)
{
    $message = "Stable release blocked. Signed driver $($set.Version) is already released as $releaseTag."
    Write-Report 'Signed driver is already released' @($message, '',
        'A new Stable release needs a newly signed driver version in signed-drivers/ (signed-drivers/README.md).') -Failed
    throw $message
}
$work = Join-Path $root "artifacts/signed-release/work-$([guid]::NewGuid().ToString('N'))"
try
{
    try
    {
        $manifest = Get-Submission $set.Version $Repository (Join-Path $work 'submission')
        $record = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
        if ($record.version -cne $set.Version)
        {
            throw "Submission version $($record.version) differs from signed-drivers/$($set.Version)/."
        }
        $head = & git -C $root rev-parse HEAD
        if ($LASTEXITCODE) { throw 'Cannot determine the release commit.' }
        & git -C $root merge-base --is-ancestor $record.commit HEAD
        if ($LASTEXITCODE) { throw "The signed driver was built from $($record.commit), which is not in the history of this build." }
        $changed = @(& git -C $root diff --name-only $record.commit $head -- @driverInputs)
        if ($LASTEXITCODE) { throw 'Cannot compare the driver sources.' }
    }
    catch
    {
        Write-Report 'Signed driver compatibility could not be verified' @(
            "Stable release blocked. Could not compare signed driver $($set.Version) with this build.",
            '', 'See the step log for the submission or Git error.'
        ) -Failed
        throw
    }
    $comparison = "Signed driver **$($set.Version)** ($($record.commit)) compared with build **$BuildVersion** ($head)."
    if ($changed.Count)
    {
        $artifact = "$name-attestation-$BuildVersion-unsigned"
        $replacement = "$name-$BuildVersion-x64-attestation-unsigned.cab"
        $message = "Stable release blocked. Driver $($set.Version) is outdated. Submit $replacement for Microsoft signing."
        $lines = @($message, '', $comparison, '', '### Changed files', '')
        $lines += @($changed | ForEach-Object { '    ' + $_ })
        $lines += @('', '### How to release', '',
            "1. Download **$artifact** from this run's artifacts.",
            "2. Submit **$replacement** to Microsoft Partner Center.",
            "3. Commit the returned ZIP unchanged in **signed-drivers/$BuildVersion/** on master.",
            '4. Run the workflow again on master with the signed Stable release option checked.')
        Write-Report 'Signed driver is outdated' $lines -Failed
        throw "$message Changed files: $($changed -join ', ')."
    }
    Write-Report 'Signed driver sources match' @($comparison, '', 'No driver inputs changed. Package and signature checks follow.')

    # Import-Signed.ps1 checks the archive hash against what we pass, so pass the hash of the committed zip: the commit
    # on master is the record of what the maintainers accepted from Partner Center.
    $zipHash = (Get-FileHash -LiteralPath $set.Zip -Algorithm SHA256).Hash
    $returned = Join-Path $root 'artifacts/returned'
    $before = @(Get-ChildItem -LiteralPath $returned -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName)
    & "$PSScriptRoot/Import-Signed.ps1" -Manifest $manifest -SignedZip $set.Zip -ExpectedZipSha256 $zipHash
    $runs = @(Get-ChildItem -LiteralPath $returned -Directory | Where-Object { $_.FullName -notin $before })
    if ($runs.Count -ne 1)
    {
        throw 'Import-Signed.ps1 did not write exactly one verified package.'
    }
    $label = "$name-$($set.Version)-x64-Microsoft"
    $output = Join-Path $runs[0].FullName 'output'
    $directory = Join-Path $root "artifacts/signed-release/$BuildVersion"
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    foreach ($file in "$label.zip", "$label.json")
    {
        if (-not (Test-Path -LiteralPath (Join-Path $output $file) -PathType Leaf))
        {
            throw "The verified package has no $file."
        }
        Copy-Item -LiteralPath (Join-Path $output $file) -Destination $directory
    }
    Get-ChildItem -LiteralPath $directory -File | Where-Object Name -ne 'SHA256SUMS.txt' | Sort-Object Name | ForEach-Object {
        "$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant())  $($_.Name)"
    } | Set-Content -LiteralPath (Join-Path $directory 'SHA256SUMS.txt') -Encoding ascii
    if ($env:GITHUB_OUTPUT)
    {
        "directory=$directory" >> $env:GITHUB_OUTPUT
        "driverVersion=$($set.Version)" >> $env:GITHUB_OUTPUT
        "releaseTag=$releaseTag" >> $env:GITHUB_OUTPUT
    }
    Write-Host "Signed release $releaseTag with driver $($set.Version): $directory"
}
finally
{
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

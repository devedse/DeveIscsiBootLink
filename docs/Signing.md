# Signing and distribution

The Release pipeline builds the x64 SYS once. Its pristine bytes, matching PDB, stamped INF and unsigned CAT are packaged in the attestation CAB. The JSON next to the CAB records their hashes, commit and version. The build reopens the CAB with 7-Zip, checks every hash and verifies PDB identity. No one has submitted this package to Microsoft.

In every Release build a separate copy of the same Release binary receives a disposable, nonexportable test signature. Inf2Cat runs again over that file before signing the lab catalog. The pipeline checks PE equivalence and catalog membership, exports only the public certificate and deletes the private key. The lab ZIP is for a preconfigured isolated test machine only. It cannot run on an ordinary production Secure Boot machine. No script changes trust policy, test mode, Secure Boot or BitLocker settings.

Every push publishes the build as a GitHub prerelease (beta from master, alpha from other branches) with the Lab ZIP, the attestation-unsigned CAB, its JSON and SHA256SUMS. Release assets do not expire, so the submission stays available for verifying a returned signature later.

## Publisher handoff

The routine path is [signed-drivers/README.md](../signed-drivers/README.md): submit the CAB of a qualified beta build, commit the returned zip unchanged under `signed-drivers/<version>/` on master, and run the GitHubActionsBuilds workflow on master with *signed_release* ticked. That run verifies the set with `build/Import-Signed.ps1` (through `build/Build-SignedRelease.ps1`) and publishes a Stable release only if every check passes.

1. Preserve the exact build, commit, CAB, adjacent JSON, SHA256SUMS and test results. Confirm the intended Windows client versions and publisher eligibility against [Microsoft driver signing guidance](https://learn.microsoft.com/en-us/windows-hardware/drivers/dashboard/driver-signing-offerings). Attestation is for eligible testing. Discuss WHCP and HLK requirements for wider distribution.
2. Give the publisher the reviewed sources and the original unsigned CAB plus hash. The publisher signs a copy of the CAB with their registered credential and submits through Partner Center. Keep all private keys and account access outside GitHub. Never submit the Lab ZIP or sign a modified INF.
3. Preserve the entire returned archive, submission ID and SHA-256. Verify the signed SYS and catalog, original INF and exact PE contents on Windows before creating a deployment package. A Microsoft signature says nothing about shutdown correctness. Repeat qualification on the actual signed package.
4. Any binary or INF change needs a separate submission. Keep QueueCache and this filter independent.

The WDK imports, NuGet restore, symbol and PE/catalog checks are adapted from [QueueCache](https://github.com/devedse/QueueCache/tree/93be434) under its MIT license. No QueueCache driver code, certificate, company identity or binaries are bundled.

## Verify returned files on Windows

CI does this for the newest committed set. To check a returned archive by hand before committing it, use a clean checkout containing the submission commit. Keep the original unsigned CAB and matching JSON together. Obtain the expected SHA-256 of the entire returned ZIP from the publisher over a trusted channel.

```powershell
./build/Import-Signed.ps1 -Manifest $originalManifest -SignedZip $partnerCenterZip -ExpectedZipSha256 $publisherHash
```

The importer verifies the source history, original CAB hashes, returned archive hash, unchanged INF and Authenticode image digest, PDB identity, expected signer, kernel policy and catalog membership. Only a passing return produces a Microsoft ZIP and evidence JSON under artifacts/returned. It does not publish or install the result. Review unexpected changes with the publisher. The positive Microsoft-return case requires a real submission. CI uses the test-signed ZIP as a negative control.

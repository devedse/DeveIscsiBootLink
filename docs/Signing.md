# Signing and distribution

The Release pipeline builds the x64 SYS once. Its pristine bytes, matching PDB, stamped INF and unsigned CAT are packaged in the attestation CAB. The JSON next to the CAB records their hashes, commit and version. The build reopens the CAB with 7-Zip, checks every hash and verifies PDB identity. No one has submitted this package to Microsoft.

On master a separate copy of the same Release binary receives a disposable, nonexportable test signature. Inf2Cat runs again over that file before signing the lab catalog. The pipeline checks PE equivalence and catalog membership, exports only the public certificate and deletes the private key. The lab ZIP is for a preconfigured isolated test machine only. It cannot run on an ordinary production Secure Boot machine. No script changes trust policy, test mode, Secure Boot or BitLocker settings.

## Publisher handoff

1. Preserve the exact build, commit, CAB, adjacent JSON, SHA256SUMS and test results. Confirm the intended Windows client versions and publisher eligibility against [Microsoft driver signing guidance](https://learn.microsoft.com/en-us/windows-hardware/drivers/dashboard/driver-signing-offerings). Attestation is for eligible testing. Discuss WHCP and HLK requirements for wider distribution.
2. Give the publisher the reviewed sources and the original unsigned CAB plus hash. The publisher signs a copy of the CAB with their registered credential and submits through Partner Center. Keep all private keys and account access outside GitHub. Never submit the Lab ZIP or sign a modified INF.
3. Preserve the entire returned archive, submission ID and SHA-256. Verify the signed SYS and catalog, original INF and exact PE contents on Windows before creating a deployment package. A Microsoft signature says nothing about shutdown correctness. Repeat qualification on the actual signed package.
4. Any binary or INF change needs a separate submission. Keep QueueCache and this filter independent.

The WDK imports, NuGet restore, symbol and PE/catalog checks are adapted from [QueueCache](https://github.com/devedse/QueueCache/tree/93be434) under its MIT license. No QueueCache driver code, certificate, company identity or binaries are bundled.

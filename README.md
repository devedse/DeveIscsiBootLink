# DeveIscsiBootLink

[![GitHubActionsBuilds](https://github.com/devedse/DeveIscsiBootLink/actions/workflows/githubactionsbuilds.yml/badge.svg)](https://github.com/devedse/DeveIscsiBootLink/actions/workflows/githubactionsbuilds.yml)

A Windows x64 KMDF upper filter for an iSCSI boot disk and its parent Microsoft iSCSI adapter. Both depend on one USB Ethernet interface. The goal is to keep the NIC powered for the disk's final cache flush and the adapter's iSCSI logout.

**Experimental, boot-critical software.** Use only a disposable offline copy with an independent recovery path. A rejected driver, a stalled PnP request or an incorrect filter registration can prevent boot or lose data. Hardware behavior, Windows servicing and Microsoft signing are unverified. No production deployment is recommended.

## Start here

Every pushed build is published as a [GitHub prerelease](https://github.com/devedse/DeveIscsiBootLink/releases): `<version>-beta` from master, `<version>-alpha-<branch>` from other branches. Take the `*-x64-Lab.zip` of the release for the exact reviewed commit and check it against the release's `SHA256SUMS.txt`. Follow [Lab deployment and recovery](docs/Lab.md) before making any change. The lab artifact requires an already configured test-signing environment.

The included offline PowerShell installer and [DevePXEBoot integration contract](docs/DevePXEBoot.md) use the same registration plan. There is no resident application, network service, class filter or GUI. The INF by itself does not select either device. DevePXEBoot does not automatically consume this package yet.

| Mode | Behavior after disk start |
| --- | --- |
| Observe (default) | Verify the disk, parent adapter and USB NIC. Close the temporary NIC target. |
| Linked | Register real special-file usage dependencies and report the NIC as a power prerequisite on both storage stacks. |

Use a new schema 2 profile. Older installers only handle the disk filter and can leave an adapter attached to a missing service. Use the [two-device recovery procedure](docs/Lab.md#undo) for an experimental installation.

All modes require an exact profile captured on the same Windows installation. Missing or ambiguous paths are unsupported. The driver has no user control device or private IOCTL. It does not patch the initiator, change NIC settings, manufacture successful completions or shorten storage timeouts.

Read [Driver design and limits](docs/Driver.md) for shutdown ordering, real usage notifications and removal. On Modern Standby systems that drop the link before kernel shutdown, keep NicActiveKeeper installed separately. It is not bundled here.

## Build and verification

Windows 11 x64 24H2 and 25H2 clients are the initial targets. Local builds require PowerShell 7, Git, 7-Zip, Visual Studio 2026 with C++ desktop build tools and Windows driver tooling. The build restores pinned Windows SDK and WDK NuGet packages (10.0.28000.3231). KMDF 1.33 is in-box on the target systems.

```powershell
./build/Build.ps1 -Configuration Debug -Version 0.1.0.1
./build/Build.ps1 -Configuration Release -Version 0.1.0.1 -Lab
```

Choose a fresh four-part version for each build. Outputs are under `artifacts/out/<configuration>/<version>`. Pushes and pull requests run the policy and registration tests, compile both x64 configurations with warnings treated as errors, check native symbols, run InfVerif /h and Inf2Cat and validate the submission CAB. Every Release build additionally creates a disposable lab signature, installs the resulting archive into a synthetic SYSTEM hive, verifies rollback and tests rejection by the publisher import path. CI never loads the driver.

The [GitHubActionsBuilds](.github/workflows/githubactionsbuilds.yml) workflow numbers every build from one counter (`v1-build-number-N` tags): build N is version `1.0.N` (driver version
`1.0.N.0`; a re-run gets `1.0.N.1`). Every push to a branch publishes a test-signed prerelease: beta from master, alpha from other branches. A Stable release with a Microsoft-signed driver is built only by hand: commit the signed set under [signed-drivers/](signed-drivers/README.md) on master, then run the workflow on master with *signed_release* ticked. It gets the version of its driver: the signed driver of `1.0.N-beta` is released as `1.0.N`.

| File | Purpose |
| --- | --- |
| `*-Lab.zip` | Test-signed driver, matching PDB, CAT, INF, public test certificate, installation scripts and documentation |
| `*-attestation-unsigned.cab` and adjacent JSON | Original unsigned submission and file hashes for an authorized publisher |
| `*-unsigned.zip` | Unsigned debugging and inspection inputs |
| `SHA256SUMS.txt` | Checksums of the artifacts in that configuration |
| `*-Microsoft.zip` and adjacent JSON | Stable releases only: the Microsoft-signed driver with the installation scripts, and its verification record |

See [Signing](docs/Signing.md) for the separate Microsoft return verifier. This project uses MIT-licensed build components from QueueCache. See [LICENSE](LICENSE).

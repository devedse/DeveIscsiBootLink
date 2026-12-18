# Laptop lab handoff

Use an isolated, recoverable copy. Keep the known-good NIC-active service and existing NIC driver, original Intel IPF filter, power settings and iSCSI timeouts unchanged. Start with the existing baseline evidence. For an image with established device identities the next measured run can use Linked directly. Keep host-side logs private. Do not edit the production target or the only copy of a working system.

## Preconditions

- Use a disposable, isolated x64 Windows 11 client with a verified fallback boot and an independent restorable snapshot. Keep the BitLocker recovery path. Make sure a debugger and host-side traces are working before changing the boot image.
- Use an already configured lab environment that accepts this test signature. A test signature alone does not make the SYS production-trusted. No installer step changes the system trust store or code integrity policy. If the machine cannot load the test package, stop before registering the boot filter.
- Obtain the Lab ZIP from the GitHub prerelease (or the Release artifact) of a trusted run of the reviewed commit. Check the lab ZIP SHA-256 against the recorded build output before running any scripts. The included manifest checks file consistency, not the authenticity of the outer archive. Keep the exact ZIP, profile and previous image for recovery.
- Connect the intended USB NIC to its normal port. A change in the device instance, iSCSI disk, parent iSCSI adapter, port, interface name or Windows installation requires a fresh capture. Do not reuse the example identifiers in the tests.

## Capture on the working laptop

From the extracted package root, run elevated native x64 Windows PowerShell. Use an existing local folder for the private profile. This command queries the disk parent, single boot iSCSI TCP connection and physical NIC owning its local IP. It does not configure the driver.

```powershell
.\deploy\Get-BootLinkProfile.ps1 -OutFile .\boot-profile.json
Get-Content .\boot-profile.json
```

Check the schema 2 profile, disk, parent adapter and USB VID/PID against Device Manager and the lab boot path. If discovery cannot establish one unambiguous active connection, leave the image unchanged. Transfer the profile securely to the offline operator. The profile contains device identifiers.

## Install on an offline snapshot

Disconnect the lab initiator and confirm exclusive access. On a separate Windows host attach only a working copy of the captured installation. In this example Windows is under `E:\Windows`. Verify the drive letter. The script loads the offline SYSTEM hive and operates on the default control set. Even inspection can replay registry logs. The original image must stay offline and unchanged.

```powershell
$image = @{ WindowsDirectory='E:\Windows'; Profile='.\boot-profile.json'; DisposableSnapshot=$true }
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
.\deploy\Set-OfflineBootLink.ps1 @image -Action Install -Mode Linked -AllowLab -WhatIf
.\deploy\Set-OfflineBootLink.ps1 @image -Action Install -Mode Linked -AllowLab
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
```

Expect mode 2, schema 2, the service present and one `DeveIscsiBootLink` entry in each of `UpperFilters` (disk) and `AdapterUpperFilters` (adapter). Observe is available for identity diagnostics only. Confirm that the hive unloaded, flush and cleanly dismount before connecting the initiator. Do not install the INF as an additional registration step.

## Check the candidate

1. Capture the target traffic and session identity for the boot disk. Distinguish the Windows connection from the iPXE and deployment connections. Keep raw disk traffic private.
2. On an instrumented boot check the expected SYS version and both `disk usage dependency` and `adapter usage dependency` success records. Look for `reported disk PowerRelations` and `reported adapter PowerRelations`. A usable desktop alone can also mean pass-through. Check the real NIC boot and paging statuses and the active pagefile.
3. For the timing check, use a normal restart without the debugger. Confirm successful final writes and SYNCHRONIZE CACHE, then a Windows Logout Request for the session, a successful Logout Response and prompt target cleanup. Record the session identity, TCP close, kernel shutdown duration and packet loss. A debugger message alone cannot establish logout. Stop on storage errors, a missing pagefile, new hangs or a crash.
4. Before wider use, qualify full shutdown, Modern Standby, lid and battery behavior, Windows Update, incorrect profiles, dependency rejection, targeted Driver Verifier and recovery on expendable images. Never force-remove a live boot NIC.

## Undo

Use this version's installer and the matching schema 2 profile even when removing the earlier experimental build. **The old disk-only removal script can strand a boot filter on the iSCSI adapter.** Inspect the exact offline image on the recovery host.

```powershell
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
.\deploy\Set-OfflineBootLink.ps1 @image -Action Remove
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
```

Removal disables pairing, removes just this filter from both lists, verifies them and then deletes the service from the selected control set. The SYS remains for other control sets. Removal can be retried if the first detach was interrupted. The current tool can remove schema 1 disk-only or experimental two-device registrations when the stored identities agree with a newly captured schema 2 profile. It refuses to overwrite an older or different SYS. Use a clean snapshot for a version switch.

If the machine cannot boot or ownership is uncertain, disconnect it from the test target and revert to the pre-install snapshot. Preserve the failed copy if needed. Review `SYSTEM\Select` and both instances' `UpperFilters` in each relevant control set. Never delete or disable a driver service while either filter list references it. Never attach a second writer.

# Laptop lab handoff

The first goal is to **prove identity in Observe mode**. Keep the known-good NIC-active service and existing NIC driver, original Intel IPF filter, power settings and iSCSI timeouts unchanged. Start with a baseline without this filter. Use private host-side logs. Do not edit the production target or the only copy of a working system.

## Preconditions

- Use a disposable, isolated x64 Windows 11 client with a verified fallback boot and an independent restorable snapshot. Keep the BitLocker recovery path. Make sure a debugger and host-side traces are working before changing the boot image.
- Use an already configured lab environment that accepts this test signature. A test signature alone does not make the SYS production-trusted. No installer step changes the system trust store or code integrity policy. If the machine cannot load the test package, stop before registering the boot filter.
- Obtain the Release artifact from a trusted master run. Check the lab ZIP SHA-256 against the recorded build output before running any scripts. The included manifest checks file consistency, not the authenticity of the outer archive. Keep the exact ZIP, profile and previous image for recovery.
- Connect the intended USB NIC to its normal port. A change in the device instance, iSCSI disk, port, interface name or Windows installation requires a fresh capture. Do not reuse the example identifiers in the tests.

## Capture on the working laptop

From the extracted package root, run elevated native x64 Windows PowerShell. Use an existing local folder for the private profile. This command queries the single boot iSCSI TCP connection and the physical adapter owning its local IP. It does not configure the driver.

```powershell
.\deploy\Get-BootLinkProfile.ps1 -OutFile .\boot-profile.json
Get-Content .\boot-profile.json
```

Check the disk and USB VID/PID against Device Manager and the lab boot path. If discovery cannot establish one unambiguous active connection, leave the image unchanged. Transfer the profile securely to the offline operator. The profile contains device identifiers.

## Install on an offline snapshot

Disconnect the lab initiator and confirm exclusive access. On a separate Windows host attach only a working copy of the captured installation. In this example Windows is under `E:\Windows`. Verify the drive letter. The script loads the offline SYSTEM hive and operates on the default control set. Even inspection can replay registry logs. The original image must stay offline and unchanged.

```powershell
$image = @{ WindowsDirectory='E:\Windows'; Profile='.\boot-profile.json'; DisposableSnapshot=$true }
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
.\deploy\Set-OfflineBootLink.ps1 @image -Action Install -Mode Observe -AllowLab -WhatIf
.\deploy\Set-OfflineBootLink.ps1 @image -Action Install -Mode Observe -AllowLab
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
```

Expect mode 1, the service present and one DeveIscsiBootLink entry on the selected disk. Keep other filters intact. Confirm the hive unloaded, flush and cleanly dismount the copy before connecting the initiator. Do not run PnPUtil on the INF as an additional installation method.

## Trial sequence

1. Cold boot the copy with host-side kernel debugging ready. In WinDbg, use the matching PDB, `lm m DeveIscsiBootLink`, `!devstack` on the selected disk and NIC, and the IHVDRIVER debug print channel. Check for `DeveIscsiBootLink: observe only, verified pair`. A successful boot alone can mean pass-through. Stop if pairing failed or you cannot verify the selected devices.
2. Measure restart and full shutdown in Observe. Reattach offline and repeat Install with `-Mode Linked`. Verify `USB dependency registered` and `reported PowerRelations`. Correlate accepted disk usage notifications with real NIC usage requests, counts and lower-stack status.
3. On a fresh copy, compare Linked with `-Mode BootPaging` only after confirming the initiator does not already issue its own equivalent hold. Require exactly one successful `boot paging add` per hardware start. Check that repeated logins and D0 cycles do not accumulate references. Test normal stop and unwind only where the system can survive removal. A surprise removal is not a safe live test on the only boot path.
4. Repeat the original control. Keep the early-disconnect workaround fixed until the late ordering effect is clear. Only then evaluate the early Modern Standby issue separately. A difference between Observe and Linked could also reflect the open NIC target. Comparing Linked and BootPaging isolates the extra request.
5. On isolated expendable media, verify suspend/resume, battery and lid behavior, a Windows update restart, failure to locate a target, nonmatching hardware, lower-stack rejection, and targeted Driver Verifier runs with a recovery path. Repeat successful cases without the debugger. Do not enable broad verifier settings on a production boot image.

For each run record elapsed time from shutdown entry to reset, disk usage type and completion, last acknowledged data/flush operation, iSCSI logout or retries, TCP FIN or loss, NIC S5/D3, USB hub/controller power, and Intel UMDF completion. Correlate host and target clocks. Stop on storage errors, a new crash, stuck usage count, loss of a special file, or failed I/O. A fast reset without confirmed storage completions is a failure.

## Undo

Reattach the offline copy on the recovery host and reuse the original profile and package.

```powershell
.\deploy\Set-OfflineBootLink.ps1 @image -Action Remove
.\deploy\Set-OfflineBootLink.ps1 @image -Action Inspect
```

Removal first turns off the mode and detaches only this disk filter. It removes the owned service in the selected control set. The SYS remains on disk because other control sets may still reference it. Restore the original snapshot for a byte-for-byte rollback or a version switch. Never delete or disable a boot filter service while a filter list still refers to it.

If the machine cannot boot, disconnect it from the test target and revert to the pre-install snapshot. If investigating a failed edit, first preserve the failed copy. Inspect SYSTEM\\Select and the disk instance's UpperFilters in each relevant control set. Remove only DeveIscsiBootLink from that list before touching its service. If the hive cannot be unloaded or actual ownership is unclear, discard the copy. Never attach a second writer.

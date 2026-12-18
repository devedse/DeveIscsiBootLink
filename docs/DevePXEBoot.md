# Offline injection contract

This repository supplies the package and reference Windows installer. No endpoint, automation or change to the DevePXEBoot server is required to build the driver. Integration into an image preparation flow should be an explicit, per-image option. A freshly created image with no established device identities is unsupported.

## Inputs

- A trusted Release lab ZIP for testing, or a separately verified Microsoft-returned package. Validate the outer archive hash against an independent trusted build record. Enforce the expected signing kind. Never accept a raw driver, or put paths from an untrusted JSON document into a filesystem call.
- Capture the profile on the real working installation as described in [Lab.md](Lab.md). The profile is specific to the disk, adapter and installation. A MAC or VID/PID alone is insufficient. Support one direct USB Ethernet path. Reject multipath, virtual NICs, ambiguous addresses and PCI devices.
- The capture script also exports the reference plan. Run `.\deploy\Get-BootLinkProfile.ps1 -Plan -Mode Observe -OutFile .\registration.json`. Treat the plan as documentation for a trusted injector. Construct all file, registry and service paths from a fixed allowlist in the injector.

## Write order

Work on a detached, disposable copy. The Windows reference implementation is in `deploy/Registration.ps1`. Reproduce the same order if implementing DiscUtils integration.

1. Resolve SYSTEM's Select\\Default DWORD to ControlSetNNN. Confirm the exact disk, parent Microsoft iSCSI adapter and NIC instances under Enum. Check disk and network class GUIDs, disk service, SCSIAdapter class and iScsiPrt service, active NIC class key and paging exclusions. Check every existing filter is a REG_MULTI_SZ list entry. Preserve unrelated filters and values. Reject a conflicting service, unowned registration or different binary.
2. Verify the signed SYS and its SHA-256. Stage it as Windows\\System32\\drivers\\DeveIscsiBootLink.sys with standard restricted system-driver permissions. Flush data and verify the bytes before registration. Never grant general write access. Retain the INF, CAT, PDB and signing metadata with the original package. The offline path depends on the SYS embedded signature and does not populate the Windows Driver Store.
3. Under `Services\DeveIscsiBootLink` write DWORD Type=1, Start=0 and ErrorControl=1, REG_SZ Group=`PnP Filter`, REG_EXPAND_SZ ImagePath=`System32\drivers\DeveIscsiBootLink.sys` and the display name. Under `Parameters` write DWORD Mode=0 and BootLinkSchema=2, REG_SZ BinarySHA256, DiskInstanceId, AdapterInstanceId, NicInstanceId and NicInterface. Use the boot disk's captured `DEVPKEY_Device_Parent` for AdapterInstanceId. NicInterface contains the active NET interface in NT namespace form. Flush the service before attaching either device.
4. Append `DeveIscsiBootLink` exactly once to `UpperFilters` on the disk and on its verified `ROOT\ISCSIPRT` instance. Preserve other entries in order. Never change a class filter. Flush and read back both lists before setting Mode to 1 (Observe) or 2 (Linked). Zero and unsupported modes including the former 3 leave pairing disabled.
5. On a failed initial registration restore both prior lists before deleting the new service. During removal disable the mode, detach both instances and verify both lists before deleting the service. Retain the SYS. Follow [recovery instructions](Lab.md#undo) on failure.

The profile and registry schema are version 2. Package manifest schema stays at 1. A SYSTEM hive alone cannot prove the active route. A different target, device or installation requires a fresh capture. Reopen, verify and cleanly dismount before boot.

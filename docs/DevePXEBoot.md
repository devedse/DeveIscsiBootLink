# Offline injection contract

This repository supplies the package and reference Windows installer. No endpoint, automation or change to the DevePXEBoot server is required to build the driver. Integration into an image preparation flow should be an explicit, per-image option. A freshly created image with no established device identities is unsupported.

## Inputs

- A trusted Release lab ZIP for testing, or a separately verified Microsoft-returned package. Validate the outer archive hash against an independent trusted build record. Enforce the expected signing kind. Never accept a raw driver, or put paths from an untrusted JSON document into a filesystem call.
- Capture the profile on the real working installation as described in [Lab.md](Lab.md). The profile is specific to the disk, adapter and installation. A MAC or VID/PID alone is insufficient. Support one direct USB Ethernet path. Reject multipath, virtual NICs, ambiguous addresses and PCI devices.
- The capture script also exports the reference plan. Run `.\deploy\Get-BootLinkProfile.ps1 -Plan -Mode Observe -OutFile .\registration.json`. Treat the plan as documentation for a trusted injector. Construct all file, registry and service paths from a fixed allowlist in the injector.

## Write order

Work on a detached, disposable copy. The Windows reference implementation is in `deploy/Registration.ps1`. Reproduce the same order if implementing DiscUtils integration.

1. Resolve SYSTEM's Select\\Default DWORD to ControlSetNNN. Confirm the exact disk and NIC instances under Enum. Check disk and network class GUIDs, disk service, active NIC class key and paging exclusions. Check every existing filter is a REG_MULTI_SZ list entry. Preserve unrelated filters and values. Reject a conflicting service, unowned registration or different binary.
2. Verify the signed SYS and its SHA-256. Stage it as Windows\\System32\\drivers\\DeveIscsiBootLink.sys with standard restricted system-driver permissions. Flush data and verify the bytes before registration. Never grant general write access. Retain the INF, CAT, PDB and signing metadata with the original package. The offline path depends on the SYS embedded signature and does not populate the Windows Driver Store.
3. Under Services\\DeveIscsiBootLink write DWORD Type=1, Start=0 and ErrorControl=1, REG_SZ Group=`PnP Filter`, REG_EXPAND_SZ ImagePath=`System32\drivers\DeveIscsiBootLink.sys` and the display name. Under its Parameters key write DWORD BootLinkSchema=1, REG_SZ BinarySHA256, DiskInstanceId, NicInstanceId and NicInterface. NicInterface contains the active NET interface in NT namespace form. Set DWORD Mode last. Values 1, 2 and 3 select Observe, Linked and BootPaging. Zero or an unknown value disables pairing.
4. Append DeveIscsiBootLink once to UpperFilters on that disk instance only. Never change DiskDrive, Volume or Net class filters. No change to the network driver binding, storage timeouts or iSCSI credentials is needed. A different target instance needs a new profile.
5. Reopen, verify the stored values and cleanly dismount before boot. Preserve a working snapshot throughout. Removal detaches first. See [recovery instructions](Lab.md).

A SYSTEM hive alone cannot prove which path is active now. The driver validates device identity and bus types on each start but does not detect routing changes on the same pair. The capture tool and offline image selection form part of the trust boundary.

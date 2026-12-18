# How the filter works

The filter describes two power dependencies to Windows. The boot disk needs the USB network card for the final cache flush. The Microsoft iSCSI adapter needs the same card to send its logout. In a single debugger-assisted run of the earlier prototype (0.1.7.1), the target acknowledged both requests. That observation motivated this design. This revision needs its own hardware qualification.

## Identity and scope

The profile describes one directly attached USB Ethernet interface, one Windows iSCSI boot disk and its parent iSCSI adapter. The installer places the filter on the two storage instances. It leaves network bindings, class filters and ordinary I/O alone. Use a dedicated adapter with a single boot path. Other sessions on that adapter would share its power ordering.

The driver checks the disk class, instance, iSCSI storage bus and reported parent. It verifies the adapter instance, class and iScsiPrt service. The disk opens only an exact match from the kernel's live NET interface enumeration. It verifies the actual NIC instance, USB bus and paging policy before publishing anything. The profile capture establishes which disk contains Windows and which NIC carries the connection. The driver cannot detect subsequent routing changes.

## Attachment and lifetime

- Observe validates the device identities and closes the temporary NIC target. Linked keeps the target open and registers the disk dependency. Adapter attachment can happen before or after disk attachment. The adapter must match the verified disk parent.
- A single push lock serializes registration, ownership changes, removal and snapshots for queries. The disk owns one referenced NIC PDO. The adapter borrows that reference only while the link exists. A power query takes its own reference before leaving the lock. Pending PnP invalidations hold referenced PDOs and run after unlocking. No saved adapter handle is used after unregistering it.
- Both stacks call [WdfDeviceAddDependentUsageDeviceObject](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdfdevice/nf-wdfdevice-wdfdeviceadddependentusagedeviceobject) before publishing their respective relations. KMDF handles the real special-file requests, including failure propagation, reversal and removal. Each stack owns its own registration. The driver never generates a synthetic paging request.
- An incoming in-path notification before registration prevents a late link on that stack for the current hardware start. This avoids forwarding a later removal whose add was missed. If the disk cannot register, neither relation is published. If only adapter registration fails, the disk retains its own protection and clean logout remains unverified. Inspect both diagnostics.
- The [PowerRelations query](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/irp-mn-query-device-relations) appends the NIC PDO once and preserves existing entries. This establishes ordering during global sleep and shutdown transitions. An earlier S0 NIC power-down when Windows Connection Manager stops is a separate problem. Keep the known-good NIC-active workaround for that test.
- Adapter release removes its own usage registration. Disk release or NIC loss removes both registrations and withdraws both relations. Repeated removal has no effect. A live boot path vetoes ordinary NIC query-remove. Unexpected physical removal can still stop Windows. Do not unplug the boot NIC.

## Qualification limits

One x64 boot path only. MPIO, NIC teaming, shared adapters, PCI adapters and automatic rebinding are outside this design. Check boot, paging, dump and hibernation notifications, rollback and power transitions on a recoverable image. The C++ tests use the driver's state machine with fake framework operations. They cannot exercise KMDF dispatch, timing or physical network loss. See [lab checks](Lab.md).

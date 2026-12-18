#include <ntddk.h>
#include <wdf.h>
#include <ntddstor.h>
#include <initguid.h>
#include <devpkey.h>
#include "Policy.h"

extern "C" DRIVER_INITIALIZE DriverEntry;
EVT_WDF_DRIVER_DEVICE_ADD AddDevice;
EVT_WDF_DEVICE_PREPARE_HARDWARE Prepare;
EVT_WDF_DEVICE_RELEASE_HARDWARE Release;
EVT_WDF_DEVICE_USAGE_NOTIFICATION Usage;
EVT_WDFDEVICE_WDM_IRP_PREPROCESS Relations;
EVT_WDF_IO_TARGET_QUERY_REMOVE QueryRemove;
EVT_WDF_IO_TARGET_REMOVE_COMPLETE NicRemoved;
IO_COMPLETION_ROUTINE PagingComplete;

static const GUID NetInterface = {0xcac88484,0x7515,0x4c03,{0x82,0xe6,0x71,0xa8,0x7a,0xba,0xc3,0x61}};
static const GUID UsbBus = {0x9d7debbc,0xc85d,0x11d1,{0x9e,0xb4,0x00,0x60,0x08,0xc3,0xa1,0x9a}};
static const GUID DiskClass = {0x4d36e967,0xe325,0x11ce,{0xbf,0xc1,0x08,0x00,0x2b,0xe1,0x03,0x18}};
static const GUID AdapterClass = {0x4d36e97b,0xe325,0x11ce,{0xbf,0xc1,0x08,0x00,0x2b,0xe1,0x03,0x18}};
constexpr ULONG Tag = 'LBID';

struct Config
{
    Mode mode;
    WCHAR disk[201];
    WCHAR nic[201];
    WCHAR path[1024];
    WCHAR adapter[201];
    bool hasAdapter;
};

struct Link
{
    // Serializes reference transfer only. Never call another stack while locked.
    KSPIN_LOCK guard;
    WDFIOTARGET target;
    PDEVICE_OBJECT published;
    bool lost;
    bool releaseFailed;
    bool adapterRole;
    BootHold hold;
};
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(Link, GetLink)

// Lab experiment: the configured iSCSI adapter's filter device. The disk publishes its
// verified NIC here so the adapter also reports the NIC as a power relation, which keeps
// the NIC up through the adapter's power-down (where the initiator sends its logout).
static KSPIN_LOCK AdapterGuard;
static WDFDEVICE Adapter;
static void SetAdapterRelation(PDEVICE_OBJECT nic, PCSTR action);

static void Trace(PCSTR action, NTSTATUS status)
{
    DbgPrintEx(DPFLTR_IHVDRIVER_ID, DPFLTR_ERROR_LEVEL,
        "DeveIscsiBootLink: %s status=0x%08lx\n", action, static_cast<ULONG>(status));
}

static bool ValidString(const WCHAR* data, ULONG bytes)
{
    if (bytes < 2 * sizeof(WCHAR) || bytes % sizeof(WCHAR) != 0) return false;
    const ULONG chars = bytes / sizeof(WCHAR);
    for (ULONG i = 0; i + 1 < chars; ++i)
        if (!data[i]) return false;
    return data[chars - 1] == L'\0';
}

template<size_t N>
static bool ReadText(WDFKEY key, PCWSTR name, WCHAR (&text)[N])
{
    UNICODE_STRING value;
    RtlInitUnicodeString(&value, name);
    ULONG type = 0, bytes = 0;
    const auto status = WdfRegistryQueryValue(key, &value, sizeof(text), text, &bytes, &type);
    return NT_SUCCESS(status) && type == REG_SZ && bytes <= sizeof(text) && ValidString(text, bytes);
}

static bool ReadConfig(WDFDEVICE device, Config& config)
{
    WDFKEY key;
    if (!NT_SUCCESS(WdfDriverOpenParametersRegistryKey(WdfDeviceGetDriver(device),
        KEY_QUERY_VALUE, WDF_NO_OBJECT_ATTRIBUTES, &key))) return false;
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"Mode");
    ULONG mode = 0;
    const bool ok = NT_SUCCESS(WdfRegistryQueryULong(key, &name, &mode)) &&
        IsConfigured(static_cast<Mode>(mode)) &&
        ReadText(key, L"DiskInstanceId", config.disk) &&
        ReadText(key, L"NicInstanceId", config.nic) &&
        ReadText(key, L"NicInterface", config.path);
    config.hasAdapter = ok && ReadText(key, L"AdapterInstanceId", config.adapter);
    WdfRegistryClose(key);
    config.mode = static_cast<Mode>(mode);
    return ok;
}

static bool SameText(PCWSTR left, PCWSTR right)
{
    UNICODE_STRING a, b;
    RtlInitUnicodeString(&a, left);
    RtlInitUnicodeString(&b, right);
    return RtlEqualUnicodeString(&a, &b, TRUE) != FALSE;
}

static bool InstanceMatches(PDEVICE_OBJECT pdo, PCWSTR id)
{
    WCHAR actual[201];
    DEVPROPTYPE type = 0;
    ULONG bytes = 0;
    return NT_SUCCESS(IoGetDevicePropertyData(pdo, &DEVPKEY_Device_InstanceId,
        LOCALE_NEUTRAL, 0, sizeof(actual), actual, &bytes, &type)) &&
        type == DEVPROP_TYPE_STRING && bytes <= sizeof(actual) &&
        ValidString(actual, bytes) && SameText(actual, id);
}

static bool GuidMatches(PDEVICE_OBJECT pdo, const DEVPROPKEY& property, const GUID& expected)
{
    GUID actual = {};
    ULONG bytes = 0;
    DEVPROPTYPE type = 0;
    return NT_SUCCESS(IoGetDevicePropertyData(pdo, &property, LOCALE_NEUTRAL, 0,
        sizeof(actual), &actual, &bytes, &type)) && type == DEVPROP_TYPE_GUID &&
        bytes == sizeof(actual) && RtlEqualMemory(&actual, &expected, sizeof(actual));
}

// A captured profile can outlive a driver update. Recheck the live NIC's
// hardware and software keys and treat unreadable or malformed policy as a veto.
static bool PagingPermitted(PDEVICE_OBJECT pdo, ULONG which)
{
    HANDLE key;
    NTSTATUS status = IoOpenDeviceRegistryKey(pdo, which, KEY_QUERY_VALUE, &key);
    if (!NT_SUCCESS(status))
    {
        Trace("NIC registry open", status);
        return false;
    }
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"ExcludeFromPagingPath");
    alignas(KEY_VALUE_PARTIAL_INFORMATION) UCHAR buffer[sizeof(KEY_VALUE_PARTIAL_INFORMATION) + sizeof(ULONG)] = {};
    auto value = reinterpret_cast<PKEY_VALUE_PARTIAL_INFORMATION>(buffer);
    ULONG bytes = 0;
    status = ZwQueryValueKey(key, &name, KeyValuePartialInformation, value, sizeof(buffer), &bytes);
    ZwClose(key);
    if (status == STATUS_OBJECT_NAME_NOT_FOUND) return true;
    if (!NT_SUCCESS(status) || value->Type != REG_DWORD || value->DataLength != sizeof(ULONG))
        return false;
    ULONG excluded;
    RtlCopyMemory(&excluded, value->Data, sizeof(excluded));
    return excluded == 0;
}

// Consult the lower disk stack, independent of the installer's bus check.
static bool IsIscsi(WDFDEVICE device)
{
    STORAGE_PROPERTY_QUERY query = {};
    query.PropertyId = StorageDeviceProperty;
    query.QueryType = PropertyStandardQuery;
    // Some devices return only a descriptor header if the full data does not fit.
    constexpr ULONG capacity = 4096;
    auto descriptor = static_cast<PSTORAGE_DEVICE_DESCRIPTOR>(
        ExAllocatePool2(POOL_FLAG_NON_PAGED, capacity, Tag));
    if (!descriptor) return false;
    WDF_MEMORY_DESCRIPTOR input, output;
    WDF_MEMORY_DESCRIPTOR_INIT_BUFFER(&input, &query, sizeof(query));
    WDF_MEMORY_DESCRIPTOR_INIT_BUFFER(&output, descriptor, capacity);
    WDF_REQUEST_SEND_OPTIONS options;
    WDF_REQUEST_SEND_OPTIONS_INIT(&options, WDF_REQUEST_SEND_OPTION_TIMEOUT);
    WDF_REQUEST_SEND_OPTIONS_SET_TIMEOUT(&options, WDF_REL_TIMEOUT_IN_SEC(5));
    ULONG_PTR bytes = 0;
    const auto status = WdfIoTargetSendIoctlSynchronously(WdfDeviceGetIoTarget(device),
        nullptr, IOCTL_STORAGE_QUERY_PROPERTY, &input, &output, &options, &bytes);
    if (!NT_SUCCESS(status)) Trace("disk property query", status);
    const bool match = NT_SUCCESS(status) && bytes >= RTL_SIZEOF_THROUGH_FIELD(STORAGE_DEVICE_DESCRIPTOR, BusType) &&
        descriptor->BusType == BusTypeiScsi;
    ExFreePoolWithTag(descriptor, Tag);
    return match;
}

// Never open a registry-supplied path. Require a live NET interface and use the
// kernel's copy of its name. Recheck the opened PDO before establishing any link.
static NTSTATUS OpenNic(WDFDEVICE device, const Config& config, WDFIOTARGET* result)
{
    PWSTR list = nullptr;
    auto status = IoGetDeviceInterfaces(&NetInterface, nullptr, 0, &list);
    if (!NT_SUCCESS(status)) return status;

    status = STATUS_NO_SUCH_DEVICE;
    for (PCWSTR p = list; *p; p += wcslen(p) + 1)
    {
        if (!SameText(p, config.path)) continue;
        WDFIOTARGET target;
        status = WdfIoTargetCreate(device, WDF_NO_OBJECT_ATTRIBUTES, &target);
        if (!NT_SUCCESS(status)) break;
        UNICODE_STRING name;
        RtlInitUnicodeString(&name, p);
        WDF_IO_TARGET_OPEN_PARAMS params;
        WDF_IO_TARGET_OPEN_PARAMS_INIT_OPEN_BY_NAME(&params, &name, FILE_READ_ATTRIBUTES);
        params.ShareAccess = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
        params.EvtIoTargetQueryRemove = QueryRemove;
        params.EvtIoTargetRemoveComplete = NicRemoved;
        auto link = GetLink(device);
        KIRQL irql;
        KeAcquireSpinLock(&link->guard, &irql);
        link->target = target;
        link->lost = false;
        KeReleaseSpinLock(&link->guard, irql);
        *result = target;
        status = WdfIoTargetOpen(target, &params);
        break;
    }
    ExFreePool(list);
    return status;
}

_Use_decl_annotations_
NTSTATUS PagingComplete(PDEVICE_OBJECT, PIRP, PVOID context)
{
    KeSetEvent(static_cast<PKEVENT>(context), IO_NO_INCREMENT, FALSE);
    return STATUS_MORE_PROCESSING_REQUIRED;
}

// PASSIVE_LEVEL. Send only to the independently validated network stack.
// We own the IRP until the completion routine signals, even after STATUS_PENDING.
static bool SetPaging(PDEVICE_OBJECT pdo, bool inPath)
{
    auto top = IoGetAttachedDeviceReference(pdo);
    auto irp = IoAllocateIrp(top->StackSize, FALSE);
    if (!irp)
    {
        ObDereferenceObject(top);
        Trace("paging allocation", STATUS_INSUFFICIENT_RESOURCES);
        return false;
    }
    KEVENT completed;
    KeInitializeEvent(&completed, NotificationEvent, FALSE);
    irp->IoStatus.Status = STATUS_NOT_SUPPORTED;
    irp->IoStatus.Information = 0;
    irp->RequestorMode = KernelMode;
    auto sp = IoGetNextIrpStackLocation(irp);
    RtlZeroMemory(sp, sizeof(*sp));
    sp->MajorFunction = IRP_MJ_PNP;
    sp->MinorFunction = IRP_MN_DEVICE_USAGE_NOTIFICATION;
    sp->Parameters.UsageNotification.Type = DeviceUsageTypePaging;
    sp->Parameters.UsageNotification.InPath = inPath ? TRUE : FALSE;
    IoSetCompletionRoutine(irp, PagingComplete, &completed, TRUE, TRUE, TRUE);
    (void)IoCallDriver(top, irp);
    KeWaitForSingleObject(&completed, Executive, KernelMode, FALSE, nullptr);
    const auto status = irp->IoStatus.Status;
    IoFreeIrp(irp);
    ObDereferenceObject(top);
    Trace(inPath ? "boot paging add" : "boot paging remove", status);
    return NT_SUCCESS(status);
}

static void Unlink(WDFDEVICE device, WDFIOTARGET removed)
{
    auto link = GetLink(device);
    KIRQL irql;
    KeAcquireSpinLock(&link->guard, &irql);
    if (removed && link->target != removed)
    {
        KeReleaseSpinLock(&link->guard, irql);
        return;
    }
    if (removed) link->lost = true;
    auto pdo = link->published;
    link->published = nullptr;
    auto hold = link->hold;
    link->hold = {};
    KeReleaseSpinLock(&link->guard, irql);

    if (pdo)
    {
        SetAdapterRelation(nullptr, "adapter dependency withdrawn");
        WdfDeviceRemoveDependentUsageDeviceObject(device, pdo);
        IoInvalidateDeviceRelations(WdfDeviceWdmGetPhysicalDevice(device), PowerRelations);
        const bool released = hold.Stop(removed != nullptr, [pdo](bool add) { return SetPaging(pdo, add); });
        // Only ReleaseHardware issues the balancing IRP. PnP serializes it
        // with PrepareHardware, so an unsuccessful removal blocks another add.
        if (!released) link->releaseFailed = true;
        ObDereferenceObject(pdo);
        Trace(removed ? "NIC removed, link lost" : "detached", released ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL);
    }
}

_Use_decl_annotations_
NTSTATUS QueryRemove(WDFIOTARGET target)
{
    // A boot disk cannot safely give up its live transport on request.
    auto link = GetLink(WdfIoTargetGetDevice(target));
    KIRQL irql;
    KeAcquireSpinLock(&link->guard, &irql);
    const bool needed = link->target == target && !link->lost;
    KeReleaseSpinLock(&link->guard, irql);
    if (needed) return STATUS_UNSUCCESSFUL;
    WdfIoTargetCloseForQueryRemove(target);
    return STATUS_SUCCESS;
}

_Use_decl_annotations_
void NicRemoved(WDFIOTARGET target)
{
    Unlink(WdfIoTargetGetDevice(target), target);
    WdfIoTargetClose(target);
}

static void CloseTarget(WDFDEVICE device)
{
    auto link = GetLink(device);
    KIRQL irql;
    KeAcquireSpinLock(&link->guard, &irql);
    auto target = link->target;
    link->target = nullptr;
    KeReleaseSpinLock(&link->guard, irql);
    if (target) WdfObjectDelete(target);
}

// Publish (nic) or withdraw (nullptr) the NIC as a power relation of the registered adapter.
static void SetAdapterRelation(PDEVICE_OBJECT nic, PCSTR action)
{
    KIRQL irql;
    KeAcquireSpinLock(&AdapterGuard, &irql);
    auto adapter = Adapter;
    if (adapter) WdfObjectReference(adapter);
    KeReleaseSpinLock(&AdapterGuard, irql);
    if (!adapter)
    {
        if (nic) Trace("adapter not registered, adapter relation skipped", STATUS_NOT_FOUND);
        return;
    }
    auto link = GetLink(adapter);
    if (nic) ObReferenceObject(nic);
    KeAcquireSpinLock(&link->guard, &irql);
    auto previous = link->published;
    link->published = nic;
    KeReleaseSpinLock(&link->guard, irql);
    if (previous) ObDereferenceObject(previous);
    if (previous != nic)
        IoInvalidateDeviceRelations(WdfDeviceWdmGetPhysicalDevice(adapter), PowerRelations);
    Trace(action, STATUS_SUCCESS);
    WdfObjectDereference(adapter);
}

static bool ParentIs(PDEVICE_OBJECT pdo, PCWSTR id)
{
    WCHAR parent[201];
    DEVPROPTYPE type = 0;
    ULONG bytes = 0;
    return NT_SUCCESS(IoGetDevicePropertyData(pdo, &DEVPKEY_Device_Parent,
        LOCALE_NEUTRAL, 0, sizeof(parent), parent, &bytes, &type)) &&
        type == DEVPROP_TYPE_STRING && bytes <= sizeof(parent) &&
        ValidString(parent, bytes) && SameText(parent, id);
}

// The configured adapter only registers itself; the NIC may not exist yet when it starts.
static bool RegisterAdapter(WDFDEVICE device, const Config& config)
{
    auto pdo = WdfDeviceWdmGetPhysicalDevice(device);
    if (!config.hasAdapter || !GuidMatches(pdo, DEVPKEY_Device_ClassGuid, AdapterClass) ||
        !InstanceMatches(pdo, config.adapter)) return false;
    GetLink(device)->adapterRole = true;
    KIRQL irql;
    KeAcquireSpinLock(&AdapterGuard, &irql);
    const bool first = Adapter == nullptr;
    if (first) Adapter = device;
    KeReleaseSpinLock(&AdapterGuard, irql);
    Trace(first ? "adapter registered" : "second adapter instance ignored",
        first ? STATUS_SUCCESS : STATUS_DUPLICATE_OBJECTID);
    return true;
}

static void UnregisterAdapter(WDFDEVICE device)
{
    auto link = GetLink(device);
    KIRQL irql;
    KeAcquireSpinLock(&AdapterGuard, &irql);
    if (Adapter == device) Adapter = nullptr;
    KeReleaseSpinLock(&AdapterGuard, irql);
    KeAcquireSpinLock(&link->guard, &irql);
    auto pdo = link->published;
    link->published = nullptr;
    KeReleaseSpinLock(&link->guard, irql);
    if (pdo) ObDereferenceObject(pdo);
    Trace("adapter unregistered", STATUS_SUCCESS);
}

static bool Establish(WDFDEVICE device, const Config& config)
{
    auto disk = WdfDeviceWdmGetPhysicalDevice(device);
    const bool selectedDisk = GuidMatches(disk, DEVPKEY_Device_ClassGuid, DiskClass) &&
        InstanceMatches(disk, config.disk);
    const bool iscsi = selectedDisk && IsIscsi(device);
    if (!iscsi)
    {
        Trace("disk identity or iSCSI bus mismatch", STATUS_NO_SUCH_DEVICE);
        return false;
    }

    WDFIOTARGET target = nullptr;
    auto status = OpenNic(device, config, &target);
    if (!NT_SUCCESS(status))
    {
        Trace("configured network interface unavailable", status);
        return false;
    }

    auto link = GetLink(device);
    KIRQL irql;
    KeAcquireSpinLock(&link->guard, &irql);
    auto pdo = link->lost ? nullptr : WdfIoTargetWdmGetTargetPhysicalDevice(target);
    if (pdo) ObReferenceObject(pdo);
    KeReleaseSpinLock(&link->guard, irql);
    if (!pdo) return false;

    const bool selectedNic = pdo != disk && InstanceMatches(pdo, config.nic);
    const bool usb = selectedNic && GuidMatches(pdo, DEVPKEY_Device_BusTypeGuid, UsbBus);
    if (usb && (!PagingPermitted(pdo, PLUGPLAY_REGKEY_DRIVER) ||
                !PagingPermitted(pdo, PLUGPLAY_REGKEY_DEVICE)))
    {
        Trace("NIC paging excluded or policy unreadable", STATUS_ACCESS_DENIED);
        ObDereferenceObject(pdo);
        return false;
    }
    if (!CanLink(config.mode, selectedDisk, iscsi, selectedNic, usb))
    {
        Trace(usb ? "observe only, verified pair" : "NIC identity or USB bus mismatch",
            usb ? STATUS_SUCCESS : STATUS_NO_SUCH_DEVICE);
        ObDereferenceObject(pdo);
        return false;
    }

    // KMDF forwards the disk's real usage IRPs, including removals and rollback
    // on a lower-stack failure. The optional boot reference is separate.
    status = WdfDeviceAddDependentUsageDeviceObject(device, pdo);
    if (!NT_SUCCESS(status))
    {
        Trace("usage dependency", status);
        ObDereferenceObject(pdo);
        return false;
    }
    BootHold hold = {};
    const auto send = [pdo](bool add) { return SetPaging(pdo, add); };
    KeAcquireSpinLock(&link->guard, &irql);
    const bool present = !link->lost;
    KeReleaseSpinLock(&link->guard, irql);
    const bool ready = present && hold.Start(config.mode, send);
    KeAcquireSpinLock(&link->guard, &irql);
    const bool lost = link->lost;
    if (ready && !lost)
    {
        link->published = pdo;
        link->hold = hold;
    }
    KeReleaseSpinLock(&link->guard, irql);
    if (!ready || lost)
    {
        WdfDeviceRemoveDependentUsageDeviceObject(device, pdo);
        hold.Stop(lost, send);
        ObDereferenceObject(pdo);
        return false;
    }

    IoInvalidateDeviceRelations(disk, PowerRelations);
    Trace("USB dependency registered", STATUS_SUCCESS);
    if (config.hasAdapter)
    {
        if (ParentIs(disk, config.adapter)) SetAdapterRelation(pdo, "adapter dependency registered");
        else Trace("disk parent is not the configured adapter", STATUS_NO_SUCH_DEVICE);
    }
    return true;
}

_Use_decl_annotations_
NTSTATUS Prepare(WDFDEVICE device, WDFCMRESLIST, WDFCMRESLIST)
{
    // Once per hardware start, not on each D0 transition or iSCSI reconnect.
    if (GetLink(device)->releaseFailed)
    {
        Trace("unbalanced previous boot usage, restart required", STATUS_UNSUCCESSFUL);
        return STATUS_SUCCESS;
    }
    auto config = static_cast<Config*>(ExAllocatePool2(POOL_FLAG_PAGED, sizeof(Config), Tag));
    if (config)
    {
        if (!ReadConfig(device, *config)) Trace("disabled or invalid configuration", STATUS_NOT_FOUND);
        else if (RegisterAdapter(device, *config)) {}
        else if (!Establish(device, *config)) CloseTarget(device);
        ExFreePoolWithTag(config, Tag);
    }
    else Trace("config allocation", STATUS_INSUFFICIENT_RESOURCES);
    // A failed optional pairing must not fail the disk's start.
    return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS Release(WDFDEVICE device, WDFCMRESLIST)
{
    if (GetLink(device)->adapterRole)
    {
        UnregisterAdapter(device);
        return STATUS_SUCCESS;
    }
    Unlink(device, nullptr);
    CloseTarget(device);
    return STATUS_SUCCESS;
}

_Use_decl_annotations_
void Usage(WDFDEVICE device, WDF_SPECIAL_FILE_TYPE type, BOOLEAN inPath)
{
    DbgPrintEx(DPFLTR_IHVDRIVER_ID, DPFLTR_ERROR_LEVEL,
        "DeveIscsiBootLink: accepted %s usage type=%u inPath=%u\n",
        GetLink(device)->adapterRole ? "adapter" : "disk",
        static_cast<unsigned>(type), static_cast<unsigned>(inPath));
}

// Append rather than replace any relations supplied by a higher filter. PnP
// consumes one reference per PDO and frees the returned paged buffer.
static void AppendPowerRelation(PIRP irp, PDEVICE_OBJECT nic)
{
    auto prior = reinterpret_cast<PDEVICE_RELATIONS>(irp->IoStatus.Information);
    const ULONG count = prior ? prior->Count : 0;
    if (count > 65535) return;
    for (ULONG i = 0; i < count; ++i)
        if (prior->Objects[i] == nic) return;

    const SIZE_T bytes = FIELD_OFFSET(DEVICE_RELATIONS, Objects) + (count + 1ull) * sizeof(PDEVICE_OBJECT);
    auto next = static_cast<PDEVICE_RELATIONS>(ExAllocatePool2(POOL_FLAG_PAGED, bytes, Tag));
    if (!next)
    {
        Trace("PowerRelations allocation", STATUS_INSUFFICIENT_RESOURCES);
        return;
    }
    next->Count = count + 1;
    if (prior)
    {
        RtlCopyMemory(next->Objects, prior->Objects, count * sizeof(PDEVICE_OBJECT));
        ExFreePool(prior);
    }
    ObReferenceObject(nic);
    next->Objects[count] = nic;
    irp->IoStatus.Information = reinterpret_cast<ULONG_PTR>(next);
    irp->IoStatus.Status = STATUS_SUCCESS;
    Trace("reported PowerRelations", STATUS_SUCCESS);
}

_Use_decl_annotations_
NTSTATUS Relations(WDFDEVICE device, PIRP irp)
{
    auto sp = IoGetCurrentIrpStackLocation(irp);
    if (sp->Parameters.QueryDeviceRelations.Type == PowerRelations &&
        (irp->IoStatus.Status == STATUS_NOT_SUPPORTED || NT_SUCCESS(irp->IoStatus.Status)))
    {
        auto link = GetLink(device);
        KIRQL irql;
        KeAcquireSpinLock(&link->guard, &irql);
        auto pdo = link->published;
        if (pdo) ObReferenceObject(pdo);
        KeReleaseSpinLock(&link->guard, irql);
        if (pdo)
        {
            AppendPowerRelation(irp, pdo);
            ObDereferenceObject(pdo);
        }
    }
    IoSkipCurrentIrpStackLocation(irp);
    return WdfDeviceWdmDispatchPreprocessedIrp(device, irp);
}

_Use_decl_annotations_
NTSTATUS AddDevice(WDFDRIVER, PWDFDEVICE_INIT init)
{
    WdfFdoInitSetFilter(init);
    WDF_PNPPOWER_EVENT_CALLBACKS callbacks;
    WDF_PNPPOWER_EVENT_CALLBACKS_INIT(&callbacks);
    callbacks.EvtDevicePrepareHardware = Prepare;
    callbacks.EvtDeviceReleaseHardware = Release;
    callbacks.EvtDeviceUsageNotification = Usage;
    WdfDeviceInitSetPnpPowerEventCallbacks(init, &callbacks);
    UCHAR minor = IRP_MN_QUERY_DEVICE_RELATIONS;
    auto status = WdfDeviceInitAssignWdmIrpPreprocessCallback(init, Relations, IRP_MJ_PNP, &minor, 1);
    if (!NT_SUCCESS(status)) return status;
    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&attributes, Link);
    WDFDEVICE device;
    status = WdfDeviceCreate(&init, &attributes, &device);
    if (NT_SUCCESS(status)) KeInitializeSpinLock(&GetLink(device)->guard);
    return status;
}

_Use_decl_annotations_
NTSTATUS DriverEntry(PDRIVER_OBJECT driver, PUNICODE_STRING registry)
{
    KeInitializeSpinLock(&AdapterGuard);
    WDF_DRIVER_CONFIG config;
    WDF_DRIVER_CONFIG_INIT(&config, AddDevice);
    config.DriverPoolTag = Tag;
    return WdfDriverCreate(driver, registry, WDF_NO_OBJECT_ATTRIBUTES, &config, WDF_NO_HANDLE);
}

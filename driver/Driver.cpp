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
};

struct Link
{
    WDFIOTARGET target;
    bool lost;
    bool adapterRole;
    bool earlyUsage;
    WCHAR adapterId[201];
};
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(Link, GetLink)

// One lock across both stacks. Prepare, Release, target callbacks and the two
// PnP minors intercepted below run at PASSIVE_LEVEL. No stack sends, target
// opens/closes, PnP invalidation or waits for I/O under this lock.
static EX_PUSH_LOCK PathLock;
static BootPath<WDFDEVICE, PDEVICE_OBJECT> Path = {};

struct LockedPath
{
    LockedPath()
    {
        KeEnterCriticalRegion();
        ExAcquirePushLockExclusive(&PathLock);
    }
    ~LockedPath()
    {
        ExReleasePushLockExclusive(&PathLock);
        KeLeaveCriticalRegion();
    }
    LockedPath(const LockedPath&) = delete;
    LockedPath& operator=(const LockedPath&) = delete;
};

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
    UNICODE_STRING schemaName = RTL_CONSTANT_STRING(L"BootLinkSchema");
    ULONG mode = 0, schema = 0;
    const bool ok = NT_SUCCESS(WdfRegistryQueryULong(key, &schemaName, &schema)) && schema == 2 &&
        NT_SUCCESS(WdfRegistryQueryULong(key, &name, &mode)) &&
        IsConfigured(static_cast<Mode>(mode)) &&
        ReadText(key, L"DiskInstanceId", config.disk) &&
        ReadText(key, L"NicInstanceId", config.nic) &&
        ReadText(key, L"NicInterface", config.path) &&
        ReadText(key, L"AdapterInstanceId", config.adapter);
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

static bool PropertyMatches(PDEVICE_OBJECT pdo, const DEVPROPKEY& property, PCWSTR id)
{
    WCHAR actual[201];
    DEVPROPTYPE type = 0;
    ULONG bytes = 0;
    return NT_SUCCESS(IoGetDevicePropertyData(pdo, &property,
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
        {
            LockedPath guard;
            link->target = target;
            link->lost = false;
        }
        *result = target;
        status = WdfIoTargetOpen(target, &params);
        break;
    }
    ExFreePool(list);
    return status;
}

// Only list bookkeeping occurs under PathLock. Hold PDO references, never
// borrowed WDF handles, for notifications queued after dropping the lock.
struct Changes
{
    PDEVICE_OBJECT changed[2];
    ULONG count;

    bool Matches(WDFDEVICE disk, WDFDEVICE adapter)
    {
        return SameText(GetLink(disk)->adapterId, GetLink(adapter)->adapterId);
    }

    bool AddUsage(WDFDEVICE device, PDEVICE_OBJECT nic)
    {
        // KMDF forwards the real add, failure rollback and removal on each
        // stack. A late attachment could forward a removal without its add.
        if (GetLink(device)->earlyUsage)
        {
            Trace("usage preceded dependency, skipping link", STATUS_INVALID_DEVICE_STATE);
            return false;
        }
        const auto status = WdfDeviceAddDependentUsageDeviceObject(device, nic);
        Trace(GetLink(device)->adapterRole ? "adapter usage dependency" : "disk usage dependency", status);
        return NT_SUCCESS(status);
    }

    void RemoveUsage(WDFDEVICE device, PDEVICE_OBJECT nic)
    {
        WdfDeviceRemoveDependentUsageDeviceObject(device, nic);
    }

    void Changed(WDFDEVICE device)
    {
        NT_ASSERT(count < RTL_NUMBER_OF(changed));
        auto pdo = WdfDeviceWdmGetPhysicalDevice(device);
        ObReferenceObject(pdo);
        changed[count++] = pdo;
    }

    void Notify()
    {
        for (ULONG i = 0; i < count; ++i)
        {
            IoInvalidateDeviceRelations(changed[i], PowerRelations);
            ObDereferenceObject(changed[i]);
        }
    }
};

static void Unlink(WDFDEVICE device, WDFIOTARGET removed)
{
    Changes changes = {};
    PDEVICE_OBJECT released;
    {
        LockedPath guard;
        auto link = GetLink(device);
        if (removed && link->target != removed) return;
        if (removed) link->lost = true;
        released = Path.Stop(device, changes);
    }
    changes.Notify();
    if (released) ObDereferenceObject(released);
}

_Use_decl_annotations_
NTSTATUS QueryRemove(WDFIOTARGET target)
{
    // A boot disk cannot safely give up its live transport on request.
    auto link = GetLink(WdfIoTargetGetDevice(target));
    {
        LockedPath guard;
        if (link->target == target && !link->lost) return STATUS_UNSUCCESSFUL;
    }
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
    WDFIOTARGET target;
    {
        LockedPath guard;
        target = link->target;
        link->target = nullptr;
    }
    if (target) WdfObjectDelete(target);
}

static bool RegisterAdapter(WDFDEVICE device, const Config& config)
{
    auto pdo = WdfDeviceWdmGetPhysicalDevice(device);
    if (!GuidMatches(pdo, DEVPKEY_Device_ClassGuid, AdapterClass) ||
        !PropertyMatches(pdo, DEVPKEY_Device_InstanceId, config.adapter) ||
        !PropertyMatches(pdo, DEVPKEY_Device_Service, L"iScsiPrt")) return false;

    Changes changes = {};
    bool registered;
    {
        LockedPath guard;
        auto link = GetLink(device);
        link->adapterRole = true;
        RtlCopyMemory(link->adapterId, config.adapter, sizeof(link->adapterId));
        if (config.mode == Mode::Observe)
        {
            Trace("observe only, verified adapter", STATUS_SUCCESS);
            return true;
        }
        registered = Path.StartAdapter(device, changes);
    }
    changes.Notify();
    Trace(registered ? "adapter registered" : "second adapter instance ignored",
        registered ? STATUS_SUCCESS : STATUS_DUPLICATE_OBJECTID);
    return true;
}

static bool Establish(WDFDEVICE device, const Config& config)
{
    auto disk = WdfDeviceWdmGetPhysicalDevice(device);
    const bool selectedDisk = GuidMatches(disk, DEVPKEY_Device_ClassGuid, DiskClass) &&
        PropertyMatches(disk, DEVPKEY_Device_InstanceId, config.disk);
    const bool iscsi = selectedDisk && IsIscsi(device);
    if (!iscsi || !PropertyMatches(disk, DEVPKEY_Device_Parent, config.adapter))
    {
        Trace("disk identity, iSCSI bus or parent mismatch", STATUS_NO_SUCH_DEVICE);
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
    PDEVICE_OBJECT pdo;
    {
        LockedPath guard;
        pdo = link->lost ? nullptr : WdfIoTargetWdmGetTargetPhysicalDevice(target);
        if (pdo) ObReferenceObject(pdo);
    }
    if (!pdo) return false;

    const bool selectedNic = pdo != disk && PropertyMatches(pdo, DEVPKEY_Device_InstanceId, config.nic);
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

    Changes changes = {};
    bool linked;
    {
        LockedPath guard;
        RtlCopyMemory(link->adapterId, config.adapter, sizeof(link->adapterId));
        linked = link->target == target && !link->lost && Path.StartDisk(device, pdo, changes);
    }
    changes.Notify();
    if (!linked) ObDereferenceObject(pdo);
    Trace("USB dependency registration", linked ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL);
    return linked;
}

_Use_decl_annotations_
NTSTATUS Prepare(WDFDEVICE device, WDFCMRESLIST, WDFCMRESLIST)
{
    // Once per hardware start, not on each D0 transition or iSCSI reconnect.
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
    Unlink(device, nullptr);
    CloseTarget(device);
    {
        LockedPath guard;
        GetLink(device)->earlyUsage = false;
        GetLink(device)->adapterRole = false;
    }
    return STATUS_SUCCESS;
}

_Use_decl_annotations_
void Usage(WDFDEVICE device, WDF_SPECIAL_FILE_TYPE type, BOOLEAN inPath)
{
    LockedPath guard;
    DbgPrintEx(DPFLTR_IHVDRIVER_ID, DPFLTR_ERROR_LEVEL,
        "DeveIscsiBootLink: accepted %s usage type=%u inPath=%u\n",
        GetLink(device)->adapterRole ? "adapter" : "disk",
        static_cast<unsigned>(type), static_cast<unsigned>(inPath));
}

// Append rather than replace any relations supplied by a higher filter. PnP
// consumes one reference per PDO and frees the returned paged buffer.
static void AppendPowerRelation(PIRP irp, PDEVICE_OBJECT nic, bool adapter)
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
    Trace(adapter ? "reported adapter PowerRelations" : "reported disk PowerRelations", STATUS_SUCCESS);
}

_Use_decl_annotations_
NTSTATUS Relations(WDFDEVICE device, PIRP irp)
{
    auto sp = IoGetCurrentIrpStackLocation(irp);
    if (sp->MinorFunction == IRP_MN_DEVICE_USAGE_NOTIFICATION)
    {
        if (sp->Parameters.UsageNotification.InPath)
        {
            LockedPath guard;
            if (!Path.Relation(device)) GetLink(device)->earlyUsage = true;
        }
    }
    else if (sp->Parameters.QueryDeviceRelations.Type == PowerRelations &&
        (irp->IoStatus.Status == STATUS_NOT_SUPPORTED || NT_SUCCESS(irp->IoStatus.Status)))
    {
        PDEVICE_OBJECT pdo;
        bool adapter;
        {
            LockedPath guard;
            adapter = GetLink(device)->adapterRole;
            pdo = Path.Relation(device);
            if (pdo) ObReferenceObject(pdo);
        }
        if (pdo)
        {
            AppendPowerRelation(irp, pdo, adapter);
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
    UCHAR minors[] = {IRP_MN_QUERY_DEVICE_RELATIONS, IRP_MN_DEVICE_USAGE_NOTIFICATION};
    auto status = WdfDeviceInitAssignWdmIrpPreprocessCallback(init, Relations, IRP_MJ_PNP, minors, RTL_NUMBER_OF(minors));
    if (!NT_SUCCESS(status)) return status;
    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&attributes, Link);
    WDFDEVICE device;
    return WdfDeviceCreate(&init, &attributes, &device);
}

_Use_decl_annotations_
NTSTATUS DriverEntry(PDRIVER_OBJECT driver, PUNICODE_STRING registry)
{
    ExInitializePushLock(&PathLock);
    WDF_DRIVER_CONFIG config;
    WDF_DRIVER_CONFIG_INIT(&config, AddDevice);
    config.DriverPoolTag = Tag;
    return WdfDriverCreate(driver, registry, WDF_NO_OBJECT_ATTRIBUTES, &config, WDF_NO_HANDLE);
}

#pragma once

// Mode 3 was a lab-only synthetic paging request. Never reinterpret it as Linked.
enum class Mode : unsigned int { Disabled = 0, Observe = 1, Linked = 2 };

constexpr bool IsConfigured(Mode mode)
{
    return mode == Mode::Observe || mode == Mode::Linked;
}

constexpr bool CanLink(Mode mode, bool selectedDisk, bool iscsi, bool selectedNic, bool usb)
{
    return mode == Mode::Linked && selectedDisk && iscsi && selectedNic && usb;
}

// A single configured boot path. All access, including queries and the KMDF
// dependency list operations, is serialized by the caller. A successful disk
// start transfers one NIC reference until Stop(disk). An adapter can never
// publish its own copy after the disk has dropped that reference.
template<class Device, class Nic>
class BootPath
{
    Device disk;
    Device adapter;
    Nic nic;
    bool adapterLinked;

    template<class Operations>
    void LinkAdapter(Operations& ops)
    {
        if (disk && adapter && ops.Matches(disk, adapter) && ops.AddUsage(adapter, nic))
        {
            adapterLinked = true;
            ops.Changed(adapter);
        }
    }

public:
    template<class Operations>
    bool StartAdapter(Device device, Operations& ops)
    {
        if (adapter || disk == device) return false;
        adapter = device;
        LinkAdapter(ops);
        return true;
    }

    template<class Operations>
    bool StartDisk(Device device, Nic target, Operations& ops)
    {
        if (disk || adapter == device || !target || !ops.AddUsage(device, target)) return false;
        disk = device;
        nic = target;
        ops.Changed(device);
        LinkAdapter(ops);
        return true;
    }

    Nic Relation(Device device) const
    {
        return device == disk || (adapterLinked && device == adapter) ? nic : nullptr;
    }

    template<class Operations>
    Nic Stop(Device device, Operations& ops)
    {
        if (device != disk && device != adapter) return nullptr;
        if (adapterLinked)
        {
            adapterLinked = false;
            ops.RemoveUsage(adapter, nic);
            ops.Changed(adapter);
        }
        if (adapter == device)
        {
            adapter = nullptr;
            return nullptr;
        }

        Nic released = nic;
        nic = nullptr;
        disk = nullptr;
        ops.RemoveUsage(device, released);
        ops.Changed(device);
        return released;
    }
};

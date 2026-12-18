#include "../driver/Policy.h"
#include <cassert>
#include <initializer_list>

// Model only the KMDF registration boundary. Exercise the exact state machine
// used by the driver, including both orderings of serialized competing events.
struct Endpoint
{
    bool reject;
    int adds, removes, changes;
};

struct FakeKmdf
{
    bool wrongParent;
    bool Matches(Endpoint*, Endpoint*) const { return !wrongParent; }
    bool AddUsage(Endpoint* device, int* nic)
    {
        assert(nic && device->adds == device->removes);
        if (device->reject) return false;
        ++device->adds;
        return true;
    }
    void RemoveUsage(Endpoint* device, int* nic)
    {
        assert(nic && device->adds == device->removes + 1);
        ++device->removes;
    }
    void Changed(Endpoint* device) { ++device->changes; }
};

using Path = BootPath<Endpoint*, int*>;

static void BothOrders(bool adapterFirst, bool removeAdapterFirst)
{
    Path path = {};
    FakeKmdf ops = {};
    Endpoint disk = {}, adapter = {}, other = {};
    int nic = 1;
    if (adapterFirst) assert(path.StartAdapter(&adapter, ops));
    assert(!path.Relation(&adapter));
    assert(path.StartDisk(&disk, &nic, ops));
    if (!adapterFirst) assert(path.StartAdapter(&adapter, ops));
    assert(path.Relation(&disk) == &nic && path.Relation(&adapter) == &nic);
    assert(!path.StartAdapter(&other, ops) && !path.StartDisk(&other, &nic, ops));
    assert(!path.Stop(&other, ops));
    assert(!path.Relation(&other) && other.changes == 0);
    if (removeAdapterFirst)
    {
        assert(!path.Stop(&adapter, ops));
        assert(path.Relation(&disk) == &nic && !path.Relation(&adapter));
        assert(path.StartAdapter(&adapter, ops));
        assert(path.Relation(&adapter) == &nic);
    }
    assert(path.Stop(&disk, ops) == &nic);
    assert(!path.Stop(&disk, ops)); // surprise removal followed by Release
    assert(!path.Relation(&adapter) && !path.Relation(&disk));
    assert(!path.Stop(&adapter, ops));
    assert(disk.adds == 1 && disk.removes == 1 && disk.changes == 2);
    assert(adapter.adds == (removeAdapterFirst ? 2 : 1));
    assert(adapter.removes == adapter.adds && adapter.changes == 2 * adapter.adds);
}

int main()
{
    for (unsigned int value = 0; value < 6; ++value)
    {
        auto mode = static_cast<Mode>(value);
        assert(IsConfigured(mode) == (value == 1 || value == 2));
        for (int mask = 0; mask < 16; ++mask)
            assert(CanLink(mode, mask & 1, mask & 2, mask & 4, mask & 8) ==
                (value == 2 && mask == 15));
    }
    for (bool start : {false,true})
        for (bool remove : {false,true}) BothOrders(start, remove);

    Path path = {};
    FakeKmdf ops = {};
    Endpoint disk = {}, adapter = {};
    int nic = 1;
    assert(path.StartAdapter(&adapter, ops));
    disk.reject = true;
    assert(!path.StartDisk(&disk, &nic, ops));
    assert(!path.Relation(&disk) && !path.Relation(&adapter));
    assert(!disk.changes && !adapter.changes);
    disk.reject = false;
    for (bool mismatch : {false,true})
    {
        ops.wrongParent = mismatch;
        adapter.reject = !mismatch;
        assert(path.StartDisk(&disk, &nic, ops));
        assert(path.Relation(&disk) == &nic && !path.Relation(&adapter));
        assert(path.Stop(&disk, ops) == &nic);
        assert(!adapter.changes && !adapter.adds && !adapter.removes);
    }
    assert(!path.Stop(&adapter, ops));
    assert(path.StartDisk(&disk, &nic, ops));
    assert(path.Stop(&disk, ops) == &nic);
    ops.wrongParent = false;
    assert(path.StartAdapter(&adapter, ops));
    assert(!path.Relation(&adapter)); // cannot republish the lost NIC
}

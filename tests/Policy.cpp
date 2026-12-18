#include "../driver/Policy.h"
#include <cassert>

int main()
{
    for (unsigned int value = 0; value < 6; ++value)
    {
        auto mode = static_cast<Mode>(value);
        assert(IsConfigured(mode) == (value >= 1 && value <= 3));
        for (int mask = 0; mask < 16; ++mask)
            assert(CanLink(mode, mask & 1, mask & 2, mask & 4, mask & 8) ==
                ((value == 2 || value == 3) && mask == 15));
    }
    BootHold hold = {};
    int adds = 0, drops = 0;
    auto send = [&](bool add) { (add ? adds : drops)++; return true; };
    assert(!hold.Start(Mode::Observe, send));
    assert(hold.Start(Mode::Linked, send));
    assert(!hold.Start(Mode::BootPaging, [](bool) { return false; }));
    assert(hold.Stop(false, send));
    assert(adds == 0 && drops == 0);
    assert(hold.Start(Mode::BootPaging, send));
    assert(hold.Start(Mode::BootPaging, send));
    assert(hold.Stop(false, send));
    assert(hold.Stop(false, send));
    assert(adds == 1 && drops == 1);
    assert(hold.Start(Mode::BootPaging, send));
    assert(hold.Stop(true, send));
    assert(adds == 2 && drops == 1);
    assert(hold.Start(Mode::BootPaging, send));
    assert(!hold.Stop(false, [](bool) { return false; }));
    assert(!hold.acquired);
}

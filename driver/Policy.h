#pragma once

// Values are part of the deployment contract. Unknown values must never enable a link.
enum class Mode : unsigned int { Disabled = 0, Observe = 1, Linked = 2, BootPaging = 3 };

constexpr bool IsConfigured(Mode mode)
{
    return mode == Mode::Observe || mode == Mode::Linked || mode == Mode::BootPaging;
}

constexpr bool CanLink(Mode mode, bool selectedDisk, bool iscsi, bool selectedNic, bool usb)
{
    return (mode == Mode::Linked || mode == Mode::BootPaging) &&
        selectedDisk && iscsi && selectedNic && usb;
}

// One hold belongs to one started disk. KMDF owns *other* special-file requests.
struct BootHold
{
    bool acquired;

    template<class Send> bool Start(Mode mode, Send send)
    {
        if (mode == Mode::BootPaging && !acquired)
        {
            acquired = send(true);
            return acquired;
        }
        return mode == Mode::Linked || (mode == Mode::BootPaging && acquired);
    }

    template<class Send> bool Stop(bool surprise, Send send)
    {
        if (!acquired) return true;
        acquired = false;
        // A removed stack must not be sent another IRP.
        return surprise || send(false);
    }
};

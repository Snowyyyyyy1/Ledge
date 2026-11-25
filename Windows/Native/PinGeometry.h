#pragma once

#include <algorithm>
#include <optional>

namespace ledge::native {

// Win32-free so the geometry contract compiles and runs on any host
// (tests/pin_geometry_test.py). Mirrors macOS SnapGeometry.pinControlLayout.
struct PinRect {
    long left = 0;
    long top = 0;
    long right = 0;
    long bottom = 0;
};

struct PinTabFrames {
    // The tab panel. Its inner edge is flush with the expanded window.
    PinRect button;
    // Pointer here extends the tab. It reaches only 12 px into the window, so
    // it no longer covers the caption buttons like the old 56 px trigger did.
    PinRect trigger;
    // Pointer here still counts as "within the window" for the collapse
    // watch. It overlaps the window, so there is no gap on the way to the tab.
    PinRect safe;
};

inline constexpr long kPinTabLogicalSize = 34;
inline constexpr long kPinTabLogicalPeek = 7;
inline constexpr long kPinTabLogicalHeight = 28;

inline long ScalePinLogical(long value, unsigned dpi) noexcept {
    const long long effective = dpi == 0 ? 96 : dpi;
    return static_cast<long>((static_cast<long long>(value) * effective + 48) / 96);
}

inline PinRect InflatePinRect(const PinRect& rect, long amount) noexcept {
    return {rect.left - amount, rect.top - amount, rect.right + amount, rect.bottom + amount};
}

// `stowedOnRight` is the edge the window is stowed at; the tab hangs on the
// opposite (outer) side, since the stow side is the screen edge. Returns
// nullopt when the tab does not fit beside the window; no tab beats one the
// user cannot reach.
inline std::optional<PinTabFrames> PinTabFramesFor(const PinRect& window, const PinRect& workArea,
                                                   bool stowedOnRight, unsigned dpi) noexcept {
    const long size = ScalePinLogical(kPinTabLogicalSize, dpi);
    const long padding = ScalePinLogical(8, dpi);
    if (workArea.right <= workArea.left || workArea.bottom - workArea.top < size) return std::nullopt;

    long x = 0;
    if (!stowedOnRight) {
        if (window.right + size > workArea.right - padding) return std::nullopt;
        x = window.right;
    } else {
        if (window.left - size < workArea.left + padding) return std::nullopt;
        x = window.left - size;
    }
    // Below the caption: hung at the very top the tab would meet the rounded
    // window corner and leave a gap. A window too short for that centres it.
    const long height = window.bottom - window.top;
    long y = height >= size + ScalePinLogical(48, dpi)
        ? window.top + ScalePinLogical(40, dpi)
        : window.top + (height - size) / 2;
    y = std::clamp(y, workArea.top, workArea.bottom - size);

    const PinRect button{x, y, x + size, y + size};
    return PinTabFrames{button, InflatePinRect(button, ScalePinLogical(12, dpi)),
                        InflatePinRect(button, ScalePinLogical(10, dpi))};
}

} // namespace ledge::native

#pragma once

namespace ledge::native {

// Elapsed-time animations need dense samples; static pointer observation does not.
constexpr unsigned WindowTickInterval(bool animating, bool observing) noexcept {
    return animating ? 8u : (observing ? 32u : 250u);
}

// The taskbar UIA worker walks Explorer's button tree cross-process. It only
// has to be fresh when a click could target a stowed window, so it runs while
// something is stowed and the pointer is in (or just left) a taskbar band.
// The linger keeps hits warm for a pointer that grazes the band on its way to
// a button; a click that arrives before the first scan falls through to
// Explorer, exactly as it does when the census is incomplete.
constexpr unsigned long long kTaskbarScanLingerMs = 3000;

constexpr bool TaskbarScanDemanded(bool hasStowedWindow, bool pointerInBand,
                                   unsigned long long now,
                                   unsigned long long lingerUntil) noexcept {
    return hasStowedWindow && (pointerInBand || now < lingerUntil);
}

} // namespace ledge::native

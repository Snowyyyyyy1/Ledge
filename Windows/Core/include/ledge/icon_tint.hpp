#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>

namespace ledge::core {

// The indicator takes its colour from the icon of the app that owns the window
// (macOS/SPEC.md §5). This is a port of macOS/Sources/Ledge/IconTint.swift, and
// its three decisions are the reason it lives here rather than in the Win32
// layer, where it could not be unit-tested:
//
// - **Vote by hue; never average.** Averaging a whole icon converges on mud for
//   any multi-hue icon, because complementary pixels cancel. Pixels are binned
//   by hue and weighted by saturation instead, so the most vivid cluster comes
//   to represent the app. Near-neutral pixels are dropped first: at 8 bits
//   their hue is quantisation noise.
// - **Keep colour apart from brightness.** An icon's own lightness must not
//   reach the screen: a dark grey icon is invisible on a dark wallpaper. The
//   seed records what colour the app is; how light it should be is decided at
//   draw time from the current appearance.
// - **Clamp perceived luma, not HSB brightness.** At the same b = 0.9 yellow
//   glares and blue sulks. With hue and saturation fixed, all three RGB
//   components scale with b, so luma does too and one division recovers the b
//   that lands inside the readable band.
//
// This matters most where SPEC §10 does: one edge holding several windows.
// Segments make each of them clickable; colour is the only thing that says
// which is which.
struct IconTint {
    double hue = 0.0;         // 0..1
    double saturation = 0.0;  // 0..1
    double brightness = 0.0;  // 0..1

    // Achromatic icons (a black or white logo) keep saturation 0 and are drawn
    // as a neutral rail rather than being forced into some invented hue.
    bool isAchromatic() const noexcept;
};

struct Rgb8 {
    std::uint8_t red = 0;
    std::uint8_t green = 0;
    std::uint8_t blue = 0;
};

// Hue-bucket vote over tightly packed RGBA8 with **straight** (not
// premultiplied) alpha. `byteCount` is the buffer length, not the pixel count.
//
// Returns no value when the buffer holds no sufficiently opaque pixel: that
// means "no icon", which is a different thing from "this icon is grey", and the
// caller has to treat it differently — fall back to the default accent rather
// than paint a grey rail.
std::optional<IconTint> extractIconTint(const std::uint8_t* rgba, std::size_t byteCount) noexcept;

// The colour that actually reaches the screen. `dark` is the system appearance,
// because the indicator floats over the wallpaper and other applications'
// windows: the real backdrop is unknowable and the appearance is the only
// available approximation.
Rgb8 resolveIconTint(IconTint tint, bool dark) noexcept;

} // namespace ledge::core

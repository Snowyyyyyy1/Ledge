#include "ledge/icon_tint.hpp"

#include <algorithm>
#include <array>
#include <cmath>

namespace ledge::core {
namespace {

// Hue bins, 15° each. Finer chops one gradient into crumbs; coarser merges
// neighbouring hues into a single bin.
constexpr int kBins = 24;
// A translucent pixel's colour was mixed with whatever is behind it, so it does
// not represent the icon.
constexpr double kAlphaFloor = 200.0 / 255.0;
// Below this saturation the hue is 8-bit quantisation noise.
constexpr double kChromaFloor = 0.15;
// Same for the pure black of shadows and outlines.
constexpr double kBrightnessFloor = 0.10;
// Under this share of chromatic weight the icon counts as monochrome. This is
// what stops "one small red dot on a black icon": the user sees a black icon,
// so the rail should be neutral too.
constexpr double kChromaticShare = 0.06;
// Saturation floor at draw time. Left as-is, a washed-out rail is not subtle,
// it is just dirty.
constexpr double kSaturationFloor = 0.45;
// Readable bands. The dark lower bound is set by the resting state: a resting
// rail is drawn at half strength, so it loses half again against a dark
// wallpaper, and no headroom means no lower bound at all (SPEC §5).
constexpr double kDarkLumaLow = 0.62;
constexpr double kDarkLumaHigh = 0.92;
constexpr double kLightLumaLow = 0.22;
constexpr double kLightLumaHigh = 0.55;

constexpr double kTau = 6.283185307179586476925286766559;

struct Hsb {
    double hue = 0.0;
    double saturation = 0.0;
    double brightness = 0.0;
};

Hsb toHsb(double r, double g, double b) noexcept {
    const double maximum = std::max({r, g, b});
    const double minimum = std::min({r, g, b});
    const double delta = maximum - minimum;

    Hsb result{};
    result.brightness = maximum;
    result.saturation = maximum <= 0.0 ? 0.0 : delta / maximum;
    if (delta <= 0.0) return result;

    double hue = 0.0;
    if (maximum == r) {
        hue = (g - b) / delta;
    } else if (maximum == g) {
        hue = 2.0 + (b - r) / delta;
    } else {
        hue = 4.0 + (r - g) / delta;
    }
    hue /= 6.0;
    if (hue < 0.0) hue += 1.0;
    if (hue >= 1.0) hue -= 1.0;
    result.hue = hue;
    return result;
}

struct Rgb {
    double red = 0.0;
    double green = 0.0;
    double blue = 0.0;
};

Rgb fromHsb(double hue, double saturation, double brightness) noexcept {
    saturation = std::clamp(saturation, 0.0, 1.0);
    brightness = std::clamp(brightness, 0.0, 1.0);
    if (saturation <= 0.0) return {brightness, brightness, brightness};

    hue -= std::floor(hue);
    const double scaled = hue * 6.0;
    const int sector = static_cast<int>(scaled) % 6;
    const double fraction = scaled - std::floor(scaled);
    const double p = brightness * (1.0 - saturation);
    const double q = brightness * (1.0 - saturation * fraction);
    const double t = brightness * (1.0 - saturation * (1.0 - fraction));

    switch (sector) {
        case 0: return {brightness, t, p};
        case 1: return {q, brightness, p};
        case 2: return {p, brightness, t};
        case 3: return {p, q, brightness};
        case 4: return {t, p, brightness};
        default: return {brightness, p, q};
    }
}

double luma(const Rgb& color) noexcept {
    return 0.299 * color.red + 0.587 * color.green + 0.114 * color.blue;
}

// Perceived luma of this hue/saturation at b = 1.
double fullBrightnessLuma(double hue, double saturation) noexcept {
    return luma(fromHsb(hue, saturation, 1.0));
}

std::uint8_t toByte(double value) noexcept {
    return static_cast<std::uint8_t>(std::lround(std::clamp(value, 0.0, 1.0) * 255.0));
}

struct Bucket {
    double weight = 0.0;
    double sinSum = 0.0;
    double cosSum = 0.0;
    double saturation = 0.0;
    double brightness = 0.0;

    void merge(const Bucket& other) noexcept {
        weight += other.weight;
        sinSum += other.sinSum;
        cosSum += other.cosSum;
        saturation += other.saturation;
        brightness += other.brightness;
    }
};

} // namespace

bool IconTint::isAchromatic() const noexcept { return saturation < kChromaFloor; }

std::optional<IconTint> extractIconTint(const std::uint8_t* rgba, std::size_t byteCount) noexcept {
    if (rgba == nullptr || byteCount < 4) return std::nullopt;

    std::array<Bucket, kBins> buckets{};
    std::size_t opaqueCount = 0;
    double opaqueBrightness = 0.0;
    double chromaticWeight = 0.0;

    for (std::size_t i = 0; i + 3 < byteCount; i += 4) {
        if (static_cast<double>(rgba[i + 3]) / 255.0 < kAlphaFloor) continue;
        const Hsb pixel = toHsb(static_cast<double>(rgba[i]) / 255.0,
                                static_cast<double>(rgba[i + 1]) / 255.0,
                                static_cast<double>(rgba[i + 2]) / 255.0);
        ++opaqueCount;
        opaqueBrightness += pixel.brightness;
        if (pixel.saturation < kChromaFloor || pixel.brightness < kBrightnessFloor) continue;

        const double angle = pixel.hue * kTau;
        const auto index = static_cast<std::size_t>(
            std::min(static_cast<int>(pixel.hue * kBins), kBins - 1));
        Bucket& bucket = buckets[index];
        bucket.weight += pixel.saturation;
        bucket.sinSum += pixel.saturation * std::sin(angle);
        bucket.cosSum += pixel.saturation * std::cos(angle);
        bucket.saturation += pixel.saturation * pixel.saturation;
        bucket.brightness += pixel.saturation * pixel.brightness;
        chromaticWeight += pixel.saturation;
    }

    if (opaqueCount == 0) return std::nullopt;
    if (chromaticWeight < kChromaticShare * static_cast<double>(opaqueCount)) {
        return IconTint{0.0, 0.0, opaqueBrightness / static_cast<double>(opaqueCount)};
    }

    // Score each bin together with its neighbours: a hue sitting exactly on a
    // bin boundary would otherwise split its vote and lose to a smaller cluster.
    std::size_t best = 0;
    double bestScore = -1.0;
    for (std::size_t i = 0; i < kBins; ++i) {
        const double score = buckets[(i + kBins - 1) % kBins].weight + buckets[i].weight +
                             buckets[(i + 1) % kBins].weight;
        if (score > bestScore) {
            bestScore = score;
            best = i;
        }
    }
    Bucket picked{};
    for (int offset = -1; offset <= 1; ++offset) {
        picked.merge(buckets[(best + static_cast<std::size_t>(offset + kBins)) % kBins]);
    }
    if (picked.weight <= 0.0) {
        return IconTint{0.0, 0.0, opaqueBrightness / static_cast<double>(opaqueCount)};
    }

    // Hue is an angle: 0 and 1 are adjacent, so it can only be averaged on the
    // unit circle. Saturation and brightness are weighted by saturation, because
    // what is wanted is how the most vivid part of the cluster looks, not its
    // mean.
    double hue = std::atan2(picked.sinSum, picked.cosSum) / kTau;
    if (hue < 0.0) hue += 1.0;
    return IconTint{hue, picked.saturation / picked.weight, picked.brightness / picked.weight};
}

Rgb8 resolveIconTint(IconTint tint, bool dark) noexcept {
    const double hue = tint.hue - std::floor(tint.hue);
    double saturation = std::clamp(tint.saturation, 0.0, 1.0);
    if (saturation >= kChromaFloor) saturation = std::max(saturation, kSaturationFloor);

    const double fullLuma = fullBrightnessLuma(hue, saturation);
    const double low = dark ? kDarkLumaLow : kLightLumaLow;
    const double high = dark ? kDarkLumaHigh : kLightLumaHigh;
    const double target = std::clamp(std::clamp(tint.brightness, 0.0, 1.0) * fullLuma, low, high);

    if (fullLuma <= 0.0) return {toByte(target), toByte(target), toByte(target)};

    double brightness = target / fullLuma;
    if (brightness > 1.0) {
        // It cannot get any brighter: the luma ceiling of a saturated blue, red
        // or purple is below the dark appearance's lower bound to begin with.
        // Trade saturation for lightness — a paler shade of the same hue, which
        // is what the system's own dark palette does. At b = 1 luma falls
        // linearly with s, so the needed s solves directly.
        brightness = 1.0;
        saturation = fullLuma >= 1.0 ? 0.0
                                     : std::clamp(saturation * (1.0 - target) / (1.0 - fullLuma),
                                                  0.0, 1.0);
    }

    const Rgb color = fromHsb(hue, saturation, brightness);
    return {toByte(color.red), toByte(color.green), toByte(color.blue)};
}

} // namespace ledge::core

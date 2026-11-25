#pragma once

#include "ledge/foreground_target.hpp"

#include <optional>

namespace ledge::native {

enum class ForegroundTargetSource {
    none,
    direct,
    remembered,
};

struct ForegroundTargetResolution {
    std::optional<core::ForegroundTarget> target;
    ForegroundTargetSource source = ForegroundTargetSource::none;

    bool usedDirectTarget() const noexcept {
        return source == ForegroundTargetSource::direct;
    }
};

// Prefer an identity captured from the current GetForegroundWindow() call.
// The remembered identity is only a fallback for moments where Ledge owns the
// foreground while its menu or companion is open; the caller must revalidate
// that fallback immediately before acting on it.
ForegroundTargetResolution ResolveForegroundTarget(
    std::optional<core::ForegroundTarget> direct,
    std::optional<core::ForegroundTarget> remembered) noexcept;

} // namespace ledge::native

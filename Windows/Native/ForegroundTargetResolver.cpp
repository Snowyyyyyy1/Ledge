#include "ForegroundTargetResolver.h"

#include <utility>

namespace ledge::native {

ForegroundTargetResolution ResolveForegroundTarget(
    std::optional<core::ForegroundTarget> direct,
    std::optional<core::ForegroundTarget> remembered) noexcept {
    if (direct.has_value()) {
        return {std::move(direct), ForegroundTargetSource::direct};
    }
    if (remembered.has_value()) {
        return {std::move(remembered), ForegroundTargetSource::remembered};
    }
    return {};
}

} // namespace ledge::native

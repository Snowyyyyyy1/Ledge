#pragma once

#include <cstdint>
#include <optional>

namespace ledge::core {

// A raw window handle is not an identity: the same process can reuse it.
struct ForegroundTarget {
    std::uintptr_t window = 0;
    std::uint32_t processId = 0;
    std::uint64_t processCreationTime = 0;
    std::uint64_t destroyGeneration = 0;

    bool operator==(const ForegroundTarget&) const = default;
};

class ForegroundTargetCache final {
public:
    // The adapter supplies nullopt for shell/own windows or failed queries.
    void Remember(std::optional<ForegroundTarget> candidate) noexcept {
        if (candidate.has_value()) target_ = candidate;
    }

    std::optional<ForegroundTarget> Target() const noexcept { return target_; }

    bool Matches(std::optional<ForegroundTarget> candidate) const noexcept {
        return target_.has_value() && candidate == target_;
    }

    void ForgetDestroyed(std::uintptr_t window) noexcept {
        if (target_.has_value() && target_->window == window) Clear();
    }

    void Clear() noexcept { target_.reset(); }

private:
    std::optional<ForegroundTarget> target_;
};

} // namespace ledge::core

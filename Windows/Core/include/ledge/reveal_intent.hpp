#pragma once

#include <cstdint>

namespace ledge::core {

// Single-use permission from a target-resolved user action, never from mere
// recent input or foreground arrival. The adapter owns input attribution and
// must Clear() on every unrelated click/key. All times are monotonic milliseconds.
class RevealIntent final {
public:
    // Every Arm replaces the previous sample, including its consumed state.
    // An unresolved target invalidates old permission rather than preserving it.
    void Arm(std::uint64_t window, std::uint64_t session, std::uint64_t now) noexcept {
        Clear();
        if (window == 0 || session == 0) return;
        window_ = window;
        session_ = session;
        at_ = now;
        consumed_ = false;
    }

    void Clear() noexcept {
        window_ = 0;
        session_ = 0;
        at_ = 0;
        consumed_ = true;
    }

    [[nodiscard]] bool Consume(std::uint64_t window, std::uint64_t session,
                               std::uint64_t now) noexcept {
        // A different window/session cannot steal the intended target's sample.
        if (consumed_ || window == 0 || session == 0 ||
            window != window_ || session != session_) {
            return false;
        }
        // Check ordering before subtraction; adding the lifetime could overflow.
        if (now < at_ || now - at_ > kLifetimeMs) {
            Clear();
            return false;
        }
        consumed_ = true;
        return true;
    }

private:
    static constexpr std::uint64_t kLifetimeMs = 750;
    std::uint64_t window_ = 0;
    std::uint64_t session_ = 0;
    std::uint64_t at_ = 0;
    bool consumed_ = true;
};

} // namespace ledge::core

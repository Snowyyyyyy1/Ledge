#pragma once

#include <cstdint>

namespace ledge::core {

enum class TaskbarToggleAction {
    none,
    expand,
    collapse,
};

// A taskbar button is an explicit toggle entry point. Its action is derived
// from the managed session state at the point where the shell button is
// resolved; foreground activation is not part of this decision.
constexpr TaskbarToggleAction taskbarToggleAction(bool managed, bool stowed,
                                                   bool expanded) noexcept {
    if (!managed || !stowed) return TaskbarToggleAction::none;
    return expanded ? TaskbarToggleAction::collapse
                    : TaskbarToggleAction::expand;
}

// Single-use authorization for a target-resolved shell click. The adapter
// must Clear() for unrelated input and Consume() only after the shell button
// and managed session have been revalidated.
class TaskbarToggleIntent final {
public:
    void Arm(std::uint64_t window, std::uint64_t session,
             TaskbarToggleAction action, std::uint64_t now) noexcept {
        Clear();
        if (window == 0 || session == 0 || action == TaskbarToggleAction::none) return;
        window_ = window;
        session_ = session;
        action_ = action;
        at_ = now;
        consumed_ = false;
    }

    void Clear() noexcept {
        window_ = 0;
        session_ = 0;
        action_ = TaskbarToggleAction::none;
        at_ = 0;
        consumed_ = true;
    }

    [[nodiscard]] bool Consume(std::uint64_t window, std::uint64_t session,
                               std::uint64_t now,
                               TaskbarToggleAction expectedAction) noexcept {
        if (consumed_ || window == 0 || session == 0 ||
            window != window_ || session != session_ || action_ != expectedAction) {
            return false;
        }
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
    TaskbarToggleAction action_ = TaskbarToggleAction::none;
    std::uint64_t at_ = 0;
    bool consumed_ = true;
};

} // namespace ledge::core

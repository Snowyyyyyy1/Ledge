// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for minimize/unminimize handling, minimized placement retries and focus-return retries
// [POS]: keeps the indicator and the queued reveal consistent while the target is minimized
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

void WindowController::CancelMinimizedSuspensionForUserMove() noexcept {
    if (!minimizedRevealQueued_ && !indicatorHiddenForMinimize_ &&
        !minimizedPlacementRetryPending_) return;

    minimizedRevealQueued_ = false;
    minimizedRestoreRect_ = {};
    minimizedRestoreRectValid_ = false;
    minimizedAfterReveal_ = false;
    minimizedWasPinned_ = false;
    minimizedExpandRetryPending_ = false;
    minimizedExpandRetryAfterReveal_ = false;
    minimizedExpandRetryCount_ = 0;
    minimizedPlacementRetryPending_ = false;
    minimizedPlacementRetryDestination_ = {};
    minimizedPlacementRetryBasis_ = {};
    minimizedPlacementRetryCount_ = 0;
    minimizedPlacementRetryAt_ = 0;
    indicatorHiddenForMinimize_ = false;
    indicatorRecoveryPending_ = false;
    indicatorRetryAt_ = 0;
    // A real drag is an explicit placement decision and therefore also
    // cancels a pin that was restored from the minimized session.
    pinned_ = false;
    expandedWatch_.reset();
    indicator_.SetPinned(false);
    pinControl_.SetPinned(false);
}

void WindowController::ScheduleMinimizedPlacementRetry(const RECT& destination,
                                                       const RECT& screenBasis) noexcept {
    if (!IsValidRect(destination) || !IsValidRect(screenBasis)) return;
    minimizedPlacementRetryPending_ = true;
    minimizedPlacementRetryDestination_ = destination;
    minimizedPlacementRetryBasis_ = screenBasis;
    const int delayShift = std::min(minimizedPlacementRetryCount_, 2);
    minimizedPlacementRetryAt_ = GetTickCount64() +
        (kMinimizedPlacementRetryDelayMs << static_cast<ULONGLONG>(delayShift));
}

void WindowController::RetryMinimizedPlacementIfNeeded() {
    if (!minimizedPlacementRetryPending_) return;
    if (!IsStowed() || !target_ || !HasValidTarget() || !IsIconic(target_)) {
        // The target may have restored itself before the bounded retry timer
        // fired. The normal non-iconic path is authoritative in that case;
        // never carry the stale minimized destination into a later minimize.
        minimizedPlacementRetryPending_ = false;
        minimizedPlacementRetryDestination_ = {};
        minimizedPlacementRetryBasis_ = {};
        minimizedPlacementRetryCount_ = 0;
        minimizedPlacementRetryAt_ = 0;
        return;
    }
    const ULONGLONG now = GetTickCount64();
    if (now < minimizedPlacementRetryAt_) return;

    const HWND strandedTarget = target_;
    if (MoveMinimizedPlacement(minimizedPlacementRetryDestination_,
                               minimizedPlacementRetryBasis_,
                               L"minimize rescue retry")) {
        minimizedPlacementRetryPending_ = false;
        minimizedPlacementRetryDestination_ = {};
        minimizedPlacementRetryBasis_ = {};
        minimizedPlacementRetryCount_ = 0;
        minimizedPlacementRetryAt_ = 0;

        const bool rescueRemoved = RemoveCurrentRescue();
        if (!rescueRemoved) rescueCleanupPending_ = true;
        ClearStowedState(rescueRemoved);
        Log(L"Rescued minimized target %p on retry", strandedTarget);
        return;
    }

    ++minimizedPlacementRetryCount_;
    if (minimizedPlacementRetryCount_ >= kMaxMinimizedPlacementRetries) {
        minimizedPlacementRetryPending_ = false;
        minimizedPlacementRetryDestination_ = {};
        minimizedPlacementRetryBasis_ = {};
        minimizedPlacementRetryAt_ = 0;
        geometryRestoreRetryAt_ = now + kGeometryRestoreRetryDelayMs;
        Log(L"Could not verify minimized target %p after %d retries; retained live session and rescue record",
            strandedTarget, kMaxMinimizedPlacementRetries);
        return;
    }
    ScheduleMinimizedPlacementRetry(minimizedPlacementRetryDestination_,
                                    minimizedPlacementRetryBasis_);
    Log(L"Minimized target %p rescue retry %d/%d scheduled",
        strandedTarget, minimizedPlacementRetryCount_, kMaxMinimizedPlacementRetries);
}

void WindowController::HandleMinimizedTarget() {
    if (!IsStowed() || !target_ || !IsIconic(target_)) return;
    indicator_.Hide();
    pinControl_.Hide();
    // Keep an unresolved minimized HWND available in the tray, but respect
    // the user's minimize. Resume rescue only after unminimize or an explicit
    // Restore(), rather than reopening it from the normal timer.
    if (geometryRestoreRetryAt_ != 0) return;
    if (minimizedPlacementRetryPending_) return;
    if (minimizedRevealQueued_ && indicatorHiddenForMinimize_ &&
        !indicatorRecoveryPending_) {
        // A minimized target follows the macOS visibility contract: its edge
        // entry is hidden while the app is unavailable, but its canonical
        // placement and any interrupted transition intent remain suspended.
        return;
    }

    RECT restoreRect = IsExpandedPlacement() ? expandedRect_ : stowedRect_;
    if (animation_.has_value()) {
        const AnimationState transition = *animation_;
        switch (transition.kind) {
            case AnimationKind::stowing:
                restoreRect = transition.target;
                break;
            case AnimationKind::expanding:
                // Restore to the last authoritative collapsed frame, then
                // replay the reveal intent once the HWND is visible again.
                restoreRect = transition.previousStowedRect;
                break;
            case AnimationKind::collapsing:
                restoreRect = transition.target;
                break;
        }
    }
    if (!IsValidRect(restoreRect)) restoreRect = stowedRect_;
    CancelAnimation();

    // Match macOS releaseAfterMinimize: a minimized HWND is still alive, but
    // its normal placement may remain at the off-screen stowed frame. Move
    // that normal placement to a reachable expanded origin while the window
    // stays minimized, verify the readback, then release the live session.
    // If placement cannot be confirmed, retain the live session as well as
    // the record so a later unminimize does not lose its recovery entry.
    const RECT placementBasis = restoreRect;
    RECT destination{};
    bool hasDestination = false;
    if (IsValidRect(originalRect_)) {
        const HMONITOR monitor = AcceptedStowedMonitor();
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (monitor && GetMonitorInfoW(monitor, &info)) {
            const auto origin = ledge::core::expandedOrigin(
                edge_, ToCoreRect(originalRect_), ToCoreRect(info.rcWork));
            if (BuildRect(origin, originalRect_.right - originalRect_.left,
                          originalRect_.bottom - originalRect_.top, destination)) {
                if (!IsReachableOnAnyMonitor(destination)) {
                    ClampRectToWork(destination, info.rcWork);
                }
                hasDestination = IsValidRect(destination);
            }
        }
    }

    const HWND strandedTarget = target_;
    if (!hasDestination) {
        geometryRestoreRetryAt_ = GetTickCount64() + kGeometryRestoreRetryDelayMs;
        Log(L"Could not compute minimized target %p rescue; retained live session and rescue record",
            strandedTarget);
        return;
    }
    if (!MoveMinimizedPlacement(destination, placementBasis,
                                L"minimize rescue placement")) {
        ScheduleMinimizedPlacementRetry(destination, placementBasis);
        Log(L"Could not verify minimized target %p rescue; retry scheduled",
            strandedTarget);
        return;
    }

    const bool rescueRemoved = RemoveCurrentRescue();
    if (!rescueRemoved) rescueCleanupPending_ = true;
    ClearStowedState(rescueRemoved);
    Log(L"Rescued minimized target %p to reachable normal placement", strandedTarget);
}

void WindowController::RequestRevealAfterMinimize() {
    if (!IsStowed() || !target_ || !IsIconic(target_)) return;
    if (!minimizedRevealQueued_) HandleMinimizedTarget();
    if (minimizedPlacementRetryPending_ || !IsStowed() || !target_) return;
    if (!IsValidRect(stowedRect_)) return;
    minimizedRevealQueued_ = true;
    minimizedRestoreRect_ = stowedRect_;
    minimizedRestoreRectValid_ = true;
    minimizedAfterReveal_ = true;
    minimizedWasPinned_ = false;
    minimizedExpandRetryPending_ = false;
    minimizedExpandRetryAfterReveal_ = false;
    minimizedExpandRetryCount_ = 0;
    Log(L"Queued reveal after minimized foreground for %p", target_);
}

void WindowController::RestoreIndicatorAfterMinimize() {
    if (!indicatorHiddenForMinimize_ || !IsStowed() || !target_ || IsIconic(target_) ||
        userMoveInProgress_) return;
    const ULONGLONG now = GetTickCount64();
    if (indicatorRetryAt_ != 0 && now < indicatorRetryAt_) return;

    const MinimizedRestore state = minimizedRevealQueued_ ? MinimizedRestore::expanding
        : IsExpandedPlacement() ? MinimizedRestore::expanded : MinimizedRestore::collapsed;
    RECT restoreRect = minimizedRestoreRectValid_ ? minimizedRestoreRect_ : stowedRect_;
    if (!IsValidRect(restoreRect)) return;

    HMONITOR monitor = MonitorFromRect(&restoreRect, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        indicatorRetryAt_ = now + kIndicatorRetryDelayMs;
        indicatorRecoveryPending_ = true;
        return;
    }

    if (!MoveTarget(restoreRect, L"minimized restore placement")) {
        indicatorRetryAt_ = now + kIndicatorRetryDelayMs;
        indicatorRecoveryPending_ = true;
        Log(L"Could not restore managed target %p to its suspended placement; retry scheduled",
            target_);
        return;
    }

    const UINT dpi = targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_;
    const auto clearSuspendedState = [this] {
        minimizedRevealQueued_ = false;
        minimizedRestoreRect_ = {};
        minimizedRestoreRectValid_ = false;
        minimizedAfterReveal_ = false;
        minimizedWasPinned_ = false;
        indicatorRetryAt_ = 0;
        minimizedExpandRetryPending_ = false;
        minimizedExpandRetryAfterReveal_ = false;
        minimizedExpandRetryCount_ = 0;
    };

    switch (state) {
        case MinimizedRestore::expanded: {
            expandedRect_ = restoreRect;
            placement_ = Placement::expanded;
            const bool restorePinned = minimizedWasPinned_;
            CommitExpanded(expandedRect_, info.rcWork, false);
            if (restorePinned) {
                pinned_ = true;
                expandedWatch_.setPinned(true);
                indicator_.SetPinned(true);
                pinControl_.SetPinned(true);
            }
            clearSuspendedState();
            indicatorHiddenForMinimize_ = false;
            Log(L"Restored expanded placement for managed target %p after minimize", target_);
            return;
        }
        case MinimizedRestore::expanding: {
            stowedRect_ = restoreRect;
            ClearExpandedPlacement();
            expandedRect_ = {};
            pinned_ = false;
            expandedWatch_.reset();
            indicator_.SetPinned(false);
            pinControl_.SetPinned(false);
            const bool shown = ShowIndicator(stowedRect_, info.rcWork, dpi);
            indicatorHiddenForMinimize_ = false;
            if (!shown) {
                Log(L"Indicator remains pending while replaying minimized expand for %p", target_);
            }
            const bool replayAfterReveal = minimizedAfterReveal_;
            clearSuspendedState();
            // A minimize during an expand must not leave the HWND at the
            // intermediate frame. It is now authoritative at collapsed, and
            // the same reveal intent can start from there.
            if (!Expand(replayAfterReveal)) {
                minimizedExpandRetryPending_ = true;
                minimizedExpandRetryAfterReveal_ = replayAfterReveal;
                minimizedExpandRetryCount_ = 1;
                indicatorRetryAt_ = GetTickCount64() + kIndicatorRetryDelayMs;
                Log(L"Restored collapsed placement for %p; expand intent retry scheduled",
                    target_);
            } else {
                Log(L"Restored collapsed placement and replayed expand intent for %p", target_);
            }
            return;
        }
        case MinimizedRestore::collapsed: {
            stowedRect_ = restoreRect;
            ClearExpandedPlacement();
            expandedRect_ = {};
            pinned_ = false;
            expandedWatch_.reset();
            indicator_.SetPinned(false);
            pinControl_.SetPinned(false);
            const bool shown = ShowIndicator(stowedRect_, info.rcWork, dpi);
            if (!shown) {
                Log(L"Could not restore indicator for managed target %p after minimize; retry scheduled",
                    target_);
                return;
            }
            clearSuspendedState();
            indicatorHiddenForMinimize_ = false;
            Log(L"Restored collapsed placement for managed target %p after minimize", target_);
            return;
        }
    }
}

void WindowController::RetryMinimizedExpand() {
    if (!minimizedExpandRetryPending_ || !IsStowed() || animation_.has_value() ||
        userMoveInProgress_ || !HasValidTarget() || IsIconic(target_)) {
        return;
    }
    const ULONGLONG now = GetTickCount64();
    if (indicatorRetryAt_ != 0 && now < indicatorRetryAt_) return;

    const bool afterReveal = minimizedExpandRetryAfterReveal_;
    minimizedExpandRetryPending_ = false;
    minimizedExpandRetryAfterReveal_ = false;
    indicatorRetryAt_ = 0;
    if (Expand(afterReveal)) {
        minimizedExpandRetryCount_ = 0;
        Log(L"Retried expand intent after minimize for %p", target_);
        return;
    }

    if (minimizedExpandRetryCount_ >= kMaxMinimizedExpandRetries) {
        minimizedExpandRetryCount_ = 0;
        Log(L"Stopped retrying expand intent after minimize for %p; indicator remains available",
            target_);
        return;
    }
    minimizedExpandRetryPending_ = true;
    minimizedExpandRetryAfterReveal_ = afterReveal;
    ++minimizedExpandRetryCount_;
    const ULONGLONG backoff = kIndicatorRetryDelayMs <<
        static_cast<ULONGLONG>(std::min(minimizedExpandRetryCount_ - 1, 3));
    indicatorRetryAt_ = now + backoff;
    Log(L"Expand intent retry after minimize failed for %p; will retry", target_);
}

void WindowController::RetryIndicatorIfNeeded() {
    if (!indicatorRecoveryPending_ || !IsStowed() || animation_.has_value() ||
        userMoveInProgress_ || !HasValidTarget()) {
        return;
    }
    const ULONGLONG now = GetTickCount64();
    if (now < indicatorRetryAt_) return;

    HMONITOR monitor = MonitorFromRect(&stowedRect_, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        indicatorRetryAt_ = now + kIndicatorRetryDelayMs;
        return;
    }
    const UINT dpi = targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_;
    if (ShowIndicator(stowedRect_, info.rcWork, dpi)) {
        indicatorHiddenForMinimize_ = false;
    }
}

void WindowController::ScheduleFocusReturnRetry() noexcept {
    if (!IsStowed() || !target_) return;
    if (focusReturnRetryCount_ >= kMaxFocusReturnRetries) {
        focusReturnPending_ = false;
        focusReturnRetryAt_ = 0;
        focusReturnRetryCount_ = 0;
        Log(L"Stopped retrying focus return for %p after %d attempts",
            target_, kMaxFocusReturnRetries);
        return;
    }

    const int scheduledAttempt = focusReturnRetryCount_++;
    const ULONGLONG delay = scheduledAttempt == 0
        ? kFocusReturnInitialDelayMs
        : kFocusReturnRetryDelayMs <<
            static_cast<ULONGLONG>(std::min(scheduledAttempt - 1, 3));
    focusReturnPending_ = true;
    focusReturnRetryAt_ = GetTickCount64() + delay;
}

void WindowController::RetryFocusReturnIfNeeded() {
    if (!focusReturnPending_ || !IsStowed() || !target_ || animation_.has_value() ||
        userMoveInProgress_ || !HasValidTarget()) {
        return;
    }
    const ULONGLONG now = GetTickCount64();
    if (now < focusReturnRetryAt_) return;
    ReturnFocus();
}

void WindowController::ScheduleRepositionRetry() noexcept {
    if (!IsStowed() || !target_) return;
    const ULONGLONG now = GetTickCount64();
    repositionRecoveryPending_ = true;
    repositionRetryAt_ = std::max(now + kIndicatorRetryDelayMs,
                                  geometrySettlingUntil_);
    if (!indicatorHiddenForMinimize_) {
        // A failed display transaction invalidates the old edge location. Hide
        // that stale affordance until the next monitor/work-area query succeeds.
        indicator_.Hide();
        indicatorRecoveryPending_ = true;
        indicatorRetryAt_ = repositionRetryAt_;
    }
}

}  // namespace ledge::native

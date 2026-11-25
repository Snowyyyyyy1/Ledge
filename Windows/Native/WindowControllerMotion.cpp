// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for MoveTarget, indicator placement after moves, and the animated expand/collapse transaction
// [POS]: the only file that creates or clears animation_; Expand/Collapse/StowAtEdge start moves here and land through Commit*
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

bool WindowController::MoveTarget(const RECT& destination, const wchar_t* operation) {
    const long long width64 = static_cast<long long>(destination.right) - destination.left;
    const long long height64 = static_cast<long long>(destination.bottom) - destination.top;
    if (width64 <= 0 || height64 <= 0 || width64 > INT_MAX || height64 > INT_MAX) {
        Log(L"Rejected out-of-range %ls RECT for %p", operation, target_);
        return false;
    }
    const int width = static_cast<int>(width64);
    const int height = static_cast<int>(height64);
    RememberAuthoredMove(destination);
    if (!SetWindowPos(target_, nullptr, destination.left, destination.top, width, height, kMoveFlags)) {
        Log(L"SetWindowPos(%ls) failed for %p: %lu", operation, target_, GetLastError());
        return false;
    }

    RECT actual{};
    if (!GetWindowRectChecked(target_, actual) || !MatchesRect(actual, destination)) {
        Log(L"SetWindowPos(%ls) verification failed for %p", operation, target_);
        return false;
    }
    return true;
}

bool WindowController::MoveMinimizedPlacement(const RECT& destination,
                                              const RECT& screenBasis,
                                              const wchar_t* operation) {
    if (!target_ || !IsIconic(target_) || !IsValidRect(destination) ||
        !IsValidRect(screenBasis)) {
        return false;
    }

    WINDOWPLACEMENT placement{sizeof(placement)};
    if (!GetWindowPlacement(target_, &placement)) {
        Log(L"GetWindowPlacement(%ls) failed for %p: %lu", operation, target_,
            GetLastError());
        return false;
    }

    const LONG placementWidth = placement.rcNormalPosition.right -
                                placement.rcNormalPosition.left;
    const LONG placementHeight = placement.rcNormalPosition.bottom -
                                 placement.rcNormalPosition.top;
    if (placementWidth <= 0 || placementHeight <= 0) {
        Log(L"GetWindowPlacement(%ls) returned an invalid normal size for %p",
            operation, target_);
        return false;
    }

    // WINDOWPLACEMENT uses workspace coordinates on some window classes and
    // screen coordinates on others. Derive the coordinate origin from the
    // current normal placement instead of assuming either contract. This
    // keeps the operation valid on secondary monitors and non-client frames.
    const long long offsetX = static_cast<long long>(placement.rcNormalPosition.left) -
                              static_cast<long long>(screenBasis.left);
    const long long offsetY = static_cast<long long>(placement.rcNormalPosition.top) -
                              static_cast<long long>(screenBasis.top);
    const long long targetLeft = static_cast<long long>(destination.left) + offsetX;
    const long long targetTop = static_cast<long long>(destination.top) + offsetY;
    const long long targetRight = targetLeft + placementWidth;
    const long long targetBottom = targetTop + placementHeight;
    if (targetLeft < std::numeric_limits<LONG>::min() ||
        targetTop < std::numeric_limits<LONG>::min() ||
        targetRight > std::numeric_limits<LONG>::max() ||
        targetBottom > std::numeric_limits<LONG>::max()) {
        Log(L"SetWindowPlacement(%ls) target is outside Win32 bounds for %p",
            operation, target_);
        return false;
    }

    placement.rcNormalPosition = {
        static_cast<LONG>(targetLeft), static_cast<LONG>(targetTop),
        static_cast<LONG>(targetRight), static_cast<LONG>(targetBottom),
    };
    if (!SetWindowPlacement(target_, &placement)) {
        Log(L"SetWindowPlacement(%ls) failed for %p: %lu", operation, target_,
            GetLastError());
        return false;
    }

    WINDOWPLACEMENT verified{sizeof(verified)};
    if (!GetWindowPlacement(target_, &verified)) {
        Log(L"GetWindowPlacement(%ls verification) failed for %p: %lu",
            operation, target_, GetLastError());
        return false;
    }
    const RECT& actual = verified.rcNormalPosition;
    if (actual.left != placement.rcNormalPosition.left ||
        actual.top != placement.rcNormalPosition.top ||
        actual.right != placement.rcNormalPosition.right ||
        actual.bottom != placement.rcNormalPosition.bottom) {
        Log(L"SetWindowPlacement(%ls) verification failed for %p", operation, target_);
        return false;
    }

    const long long projectedRight = static_cast<long long>(actual.right) - offsetX;
    const long long projectedBottom = static_cast<long long>(actual.bottom) - offsetY;
    const long long projectedLeft = static_cast<long long>(actual.left) - offsetX;
    const long long projectedTop = static_cast<long long>(actual.top) - offsetY;
    if (projectedLeft < std::numeric_limits<LONG>::min() ||
        projectedLeft > std::numeric_limits<LONG>::max() ||
        projectedTop < std::numeric_limits<LONG>::min() ||
        projectedTop > std::numeric_limits<LONG>::max() ||
        projectedRight < std::numeric_limits<LONG>::min() ||
        projectedRight > std::numeric_limits<LONG>::max() ||
        projectedBottom < std::numeric_limits<LONG>::min() ||
        projectedBottom > std::numeric_limits<LONG>::max()) {
        return false;
    }
    return projectedLeft == destination.left && projectedTop == destination.top &&
           projectedRight - projectedLeft == placementWidth &&
           projectedBottom - projectedTop == placementHeight;
}

bool WindowController::ShowIndicator(const RECT& frame, const RECT& workArea, UINT dpi) {
    // A recovery indicator is the last reachable handle after a geometry
    // failure. Do not hide it merely because the next target move is pending.
    const bool recoveryActive = geometryRestoreRetryAt_ != 0;
    const bool minimizeSuppressed = target_ && IsIconic(target_) && !recoveryActive;
    const bool maximizeSuppressed = maximizedSuspended_ && !recoveryActive;
    if (userMoveInProgress_ || maximizeSuppressed || minimizeSuppressed) {
        indicator_.Hide();
        pinControl_.Hide();
        return false;
    }
    const bool shown = indicator_.Show(frame, workArea, edge_ == ledge::core::Edge::right, dpi);
    if (shown) {
        indicatorRecoveryPending_ = false;
        indicatorRetryAt_ = 0;
        if (!target_ || !IsIconic(target_)) indicatorHiddenForMinimize_ = false;
    } else {
        indicatorRecoveryPending_ = true;
        indicatorRetryAt_ = GetTickCount64() + kIndicatorRetryDelayMs;
    }
    return shown;
}

void WindowController::EnterGeometryRecovery(const RECT& workArea, UINT dpi) {
    const ULONGLONG now = GetTickCount64();
    geometryRestoreRetryAt_ = now + kGeometryRestoreRetryDelayMs;
    // Set this before attempting ShowIndicator: a failed create/layout must
    // leave a retryable handle rather than silently preserving a hidden rail.
    indicatorRecoveryPending_ = true;
    indicatorRetryAt_ = now;
    indicator_.SetPinned(false);
    pinControl_.SetPinned(false);
    pinControl_.Hide();
    RECT resolvedWorkArea = workArea;
    if (!IsValidRect(resolvedWorkArea) && IsValidRect(stowedRect_)) {
        const HMONITOR monitor = MonitorFromRect(&stowedRect_, MONITOR_DEFAULTTONEAREST);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (monitor && GetMonitorInfoW(monitor, &info)) resolvedWorkArea = info.rcWork;
    }
    if (!IsStowed() || !target_ || !IsValidRect(stowedRect_) ||
        !IsValidRect(resolvedWorkArea)) {
        Log(L"Geometry recovery for %p has no valid indicator frame; retry remains pending",
            target_);
        return;
    }
    if (!ShowIndicator(stowedRect_, resolvedWorkArea, dpi)) {
        Log(L"Could not show geometry recovery indicator for %p; retry scheduled", target_);
    }
}

void WindowController::HandleIndicatorWindowDestroyed() noexcept {
    // WM_NCDESTROY is delivered on the same UI thread as Tick(). Avoid
    // re-entering CreateWindow here; the existing retry path owns recovery
    // and will reapply the current stack/segment layout through Show().
    if (!IsStowed() || !HasValidTarget()) return;

    indicatorRecoveryPending_ = true;
    indicatorRetryAt_ = GetTickCount64();
    Log(L"Edge indicator for managed target %p was destroyed; recovery scheduled", target_);
}

void WindowController::RestoreIndicatorAfterUserMove() {
    if (!IsStowed() || !target_ || userMoveInProgress_ || IsIconic(target_) ||
        indicatorHiddenForMinimize_ || maximizedSuspended_) {
        return;
    }
    if (!IsValidRect(stowedRect_)) {
        indicatorRecoveryPending_ = true;
        indicatorRetryAt_ = GetTickCount64() + kIndicatorRetryDelayMs;
        return;
    }
    HMONITOR monitor = MonitorFromRect(&stowedRect_, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        indicatorRecoveryPending_ = true;
        indicatorRetryAt_ = GetTickCount64() + kIndicatorRetryDelayMs;
        Log(L"Could not resolve the indicator monitor after user move for %p; retry scheduled",
            target_);
        return;
    }
    const UINT queriedDpi = GetDpiForWindow(target_);
    const UINT dpi = queriedDpi == 0
        ? (targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_) : queriedDpi;
    if (IsExpandedPlacement()) {
        // Minimize suspends the watcher. A user drag is a fresh interaction,
        // so restart the same grace/dwell contract before allowing auto-fold.
        expandedWatch_.begin(false, NowSeconds(), kRevealGraceSeconds,
                             static_cast<double>(config_.collapseDwellMs) / 1000.0);
        expandedWatch_.setPinned(pinned_);
    }
    if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
        Log(L"Could not restore the indicator after user move for %p; retry scheduled", target_);
    }
}

namespace {

LONG BlendCoordinate(LONG source, LONG target, double progress) noexcept {
    const double value = static_cast<double>(source) +
                         (static_cast<double>(target) - static_cast<double>(source)) * progress;
    const double minimum = static_cast<double>(std::numeric_limits<LONG>::min());
    const double maximum = static_cast<double>(std::numeric_limits<LONG>::max());
    return static_cast<LONG>(std::lround(std::clamp(value, minimum, maximum)));
}

RECT BlendRect(const RECT& source, const RECT& target, double progress) noexcept {
    RECT result{
        BlendCoordinate(source.left, target.left, progress),
        BlendCoordinate(source.top, target.top, progress),
        BlendCoordinate(source.right, target.right, progress),
        BlendCoordinate(source.bottom, target.bottom, progress),
    };
    // Rounding must never invert a frame, even when a very small window is
    // animated over a fractional progress value.
    result.right = std::max(result.right, result.left + 1);
    result.bottom = std::max(result.bottom, result.top + 1);
    return result;
}

} // namespace

bool WindowController::StartAnimatedMove(
    const RECT& destination, const RECT& workArea, AnimationKind kind, bool afterReveal,
    std::optional<ledge::core::RescueRecord> previousRescue,
    bool restorePinnedOnFailure) {
    if (!HasValidTarget()) return false;

    RECT source{};
    if (!GetWindowRectChecked(target_, source)) return false;

    ++animationGeneration_;
    if (animationGeneration_ == 0) ++animationGeneration_;
    ++nextAnimationId_;
    if (nextAnimationId_ == 0) ++nextAnimationId_;

    AnimationState state;
    state.generation = animationGeneration_;
    state.id = nextAnimationId_;
    state.kind = kind;
    state.source = source;
    state.target = destination;
    state.workArea = workArea;
    state.previousStowedRect = stowedRect_;
    state.previousExpandedRect = expandedRect_;
    state.startedAt = NowSeconds();
    state.durationSeconds = static_cast<double>(std::max(0, config_.slideDurationMs)) / 1000.0;
    state.animationStyle = config_.animationStyle;
    state.afterReveal = afterReveal;
    state.restorePinnedOnFailure =
        kind == AnimationKind::collapsing && restorePinnedOnFailure;
    state.previousRescue = std::move(previousRescue);
    animation_ = std::move(state);

    // The logical state changes at the beginning of a transition. This lets
    // the coordinator collapse an older sibling immediately, while the
    // physical HWND is still driven by the timer. A later request replaces
    // this state with a newer generation (latest-wins).
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    expandedWatch_.reset();
    pinControl_.Hide();
    // Pinning is an independent user intent. A transition must not silently
    // clear it; explicit collapse/sibling teardown owns that decision. The
    // initial stow path has no visible expanded state, so it is the one
    // transition that can safely normalize the pin state here.
    if (kind == AnimationKind::stowing) {
        pinned_ = false;
        indicator_.SetPinned(false);
    }
    switch (kind) {
        case AnimationKind::stowing:
            placement_ = Placement::stowed;
            expandedRect_ = {};
            stowedRect_ = destination;
            break;
        case AnimationKind::expanding:
            placement_ = Placement::expanded;
            expandedRect_ = destination;
            break;
        case AnimationKind::collapsing:
            placement_ = Placement::expanded;
            stowedRect_ = destination;
            break;
    }
    return true;
}

bool WindowController::IsAnimationCurrent(const AnimationState& state) const noexcept {
    return animation_.has_value() && animation_->generation == state.generation &&
           animation_->id == state.id;
}

void WindowController::CommitExpanded(const RECT& destination, const RECT& workArea,
                                      bool afterReveal) {
    expandedRect_ = destination;
    placement_ = Placement::expanded;
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    expandedWatch_.begin(afterReveal, NowSeconds(), kRevealGraceSeconds,
                         static_cast<double>(config_.collapseDwellMs) / 1000.0);
    pinned_ = false;
    indicator_.SetPinned(false);
    pinControl_.Update(VisibleFrame(target_, expandedRect_), workArea, edge_ == ledge::core::Edge::right,
                       false, false, indicator_.accentColor(), GetDpiForWindow(target_));
    if (!ShowIndicator(stowedRect_, workArea, GetDpiForWindow(target_))) {
        Log(L"Edge indicator refresh failed after expand for %p", target_);
    }
    // Activation belongs to the start of the interaction. A user may have
    // switched windows while we were animating; never steal it back here.
    const bool focusSucceeded = GetForegroundWindow() == target_;
    Log(L"Expanded geometry succeeded for %p; focus %ls", target_,
        focusSucceeded ? L"retained" : L"not owned; current foreground preserved");
}

void WindowController::CommitCollapsed(const RECT& destination, const RECT& workArea) {
    stowedRect_ = destination;
    ClearExpandedPlacement();
    expandedRect_ = {};
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    expandedWatch_.reset();
    stowedGeometryAuditAt_ = GetTickCount64() + kStowedGeometryAuditIntervalMs;
    geometryUnresolvedRounds_ = 0;
    geometryCorrectionFights_ = 0;
    geometryCorrectionPending_ = false;
    pinned_ = false;
    indicator_.SetPinned(false);
    pinControl_.Hide();
    if (!ShowIndicator(stowedRect_, workArea, GetDpiForWindow(target_))) {
        Log(L"Edge indicator refresh failed after collapse for %p", target_);
    }
    const bool focusReturned = ReturnFocus();
    Log(L"Collapsed geometry succeeded for %p; focus %ls", target_,
        focusReturned ? L"returned" : (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
}

void WindowController::CommitStowed(const RECT& destination, const RECT& workArea) {
    stowedRect_ = destination;
    placement_ = Placement::stowed;
    expandedRect_ = {};
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    expandedWatch_.reset();
    stowedGeometryAuditAt_ = GetTickCount64() + kStowedGeometryAuditIntervalMs;
    geometryUnresolvedRounds_ = 0;
    geometryCorrectionFights_ = 0;
    geometryCorrectionPending_ = false;
    pinned_ = false;
    indicator_.SetPinned(false);
    pinControl_.SetPinned(false);
    pinControl_.Hide();
    if (!ShowIndicator(stowedRect_, workArea, GetDpiForWindow(target_))) {
        Log(L"Edge indicator refresh failed after initial stow for %p", target_);
    }
    const bool focusReturned = ReturnFocus();
    Log(L"Stowed geometry succeeded for %p to x=%ld; focus %ls", target_,
        destination.left, focusReturned ? L"returned" :
            (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
}

void WindowController::FinishAnimation(const AnimationState& state) {
    if (!IsAnimationCurrent(state)) return;
    animation_.reset();
    switch (state.kind) {
        case AnimationKind::stowing:
            CommitStowed(state.target, state.workArea);
            break;
        case AnimationKind::expanding:
            CommitExpanded(state.target, state.workArea, state.afterReveal);
            break;
        case AnimationKind::collapsing:
            CommitCollapsed(state.target, state.workArea);
            break;
    }
}

void WindowController::HandleAnimationFailure(const AnimationState& state) {
    if (!IsAnimationCurrent(state)) return;
    animation_.reset();

    const auto currentDpi = [this] {
        const UINT queried = target_ ? GetDpiForWindow(target_) : 0;
        return queried == 0
            ? (targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_)
            : queried;
    };

    if (state.kind == AnimationKind::stowing) {
        // Initial stow is a transaction too: the rescue record and HWND
        // marker are already durable while the first slide is running. If the
        // slide cannot finish, first restore the visible original frame. A
        // successful geometry rollback is not a collapsed state, even when
        // marker/file cleanup is still pending.
        const RECT rollbackTarget = IsValidRect(state.source) ? state.source : originalRect_;
        const HANDLE ownerStart = target_ ? GetPropW(target_, kStowedOwnerStartProperty) : nullptr;
        const bool rolledBack = IsValidRect(rollbackTarget) &&
                                MoveTarget(rollbackTarget, L"stow animation rollback");
        bool maximizedRestored = rolledBack && stowedFromMaximize_ && target_ &&
                                  !IsIconic(target_) && IsZoomed(target_) != FALSE;
        if (rolledBack && stowedFromMaximize_ && target_ && !IsIconic(target_) &&
            !maximizedRestored) {
            ShowWindow(target_, SW_MAXIMIZE);
            maximizedRestored = IsZoomed(target_) != FALSE;
        }
        if (rolledBack) {
            if (stowedFromMaximize_ && !maximizedRestored) {
                Log(L"Could not restore the maximize state after stow animation rollback for %p",
                    target_);
            }
            const bool markerRemoved = RemoveStowProperties(target_);
            if (!markerRemoved) {
                // Never delete the durable rescue record while the HWND marker
                // is only partially removed. Restore the complete identity if
                // possible, so runtime state and disk recovery stay paired.
                if (!RestoreStowProperties(target_, Marker(), GetCurrentProcessId(), sessionToken_,
                                           ownerStart)) {
                    Log(L"Could not restore initial stow identity after partial cleanup for %p",
                        target_);
                }
                rescueCleanupPending_ = true;
            } else if (!RemoveCurrentRescue()) {
                // The marker is gone, but the rescue file is still the only
                // durable recovery proof. Put the marker back before retaining
                // the live cleanup session.
                if (!RestoreStowProperties(target_, Marker(), GetCurrentProcessId(), sessionToken_,
                                           ownerStart)) {
                    Log(L"Could not restore initial stow marker after rescue cleanup failure for %p",
                        target_);
                }
                rescueCleanupPending_ = true;
            } else {
                ClearStowedState(true);
                Log(L"Initial stow animation failed for %p; rolled back visibly%ls", target_,
                    maximizedRestored ? L"" : L"; maximize state could not be restored");
                return;
            }

            // The HWND is back at its verified reachable frame. Do not publish
            // an edge entry describing the abandoned animation midpoint.
            ClearStowedState(false);
            Log(L"Initial stow animation rolled back visibly for %p; cleanup remains pending%ls",
                target_, maximizedRestored ? L"" : L"; maximize state could not be restored");
            return;
        }

        // The target frame is not verified. Retain a durable session and a
        // visible recovery handle; clicking it routes through Restore(), which
        // owns the next verified geometry attempt. Never claim that the HWND
        // is physically at the edge just because the animation target was.
        placement_ = Placement::stowed;
        expandedRect_ = {};
        if (IsValidRect(state.target)) stowedRect_ = state.target;
        hoverPending_ = false;
        hoverStartedAt_ = 0;
        pinned_ = false;
        expandedWatch_.reset();
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        pinControl_.Hide();
        geometryUnresolvedRounds_ = 0;
        geometryCorrectionFights_ = 0;
        geometryCorrectionPending_ = false;
        EnterGeometryRecovery(state.workArea, currentDpi());
        Log(L"Initial stow animation rollback failed for %p; recovery indicator retained",
            target_);
        return;
    }

    if (state.kind == AnimationKind::collapsing) {
        // Collapse writes the future stowed geometry before the first frame so
        // a crash during the transition remains recoverable. If the HWND
        // cannot land, restore the previous record and the previous physical
        // expanded frame before committing any logical state.
        if (!RestorePreviousRescue(state.previousRescue)) {
            Log(L"Rescue record rollback/removal remains pending after collapse animation for %p",
                target_);
        }

        stowedRect_ = state.previousStowedRect;
        RECT actual{};
        bool restoredExpandedFrame = IsValidRect(state.previousExpandedRect) &&
                                     MoveTarget(state.previousExpandedRect,
                                                L"collapse animation rollback");
        if (restoredExpandedFrame) {
            restoredExpandedFrame = GetWindowRectChecked(target_, actual) &&
                                    IsReachableOnAnyMonitor(actual);
            if (restoredExpandedFrame) expandedRect_ = actual;
        }
        if (!restoredExpandedFrame && GetWindowRectChecked(target_, actual) &&
            IsReachableOnAnyMonitor(actual)) {
            // A user or the application may have moved the window while the
            // rollback was being attempted. A verified reachable frame is still
            // safer than claiming an unknown frame is collapsed.
            expandedRect_ = actual;
            restoredExpandedFrame = true;
        }

        if (restoredExpandedFrame) {
            placement_ = Placement::expanded;
            hoverPending_ = false;
            pinned_ = state.restorePinnedOnFailure;
            expandedWatch_.begin(false, NowSeconds(), kRevealGraceSeconds,
                                 static_cast<double>(config_.collapseDwellMs) / 1000.0);
            expandedWatch_.setPinned(pinned_);
            indicator_.SetPinned(pinned_);
            pinControl_.SetPinned(pinned_);
            ShowIndicator(stowedRect_, state.workArea, currentDpi());
            Log(L"Collapse animation could not land for %p; restored expanded frame and pin %ls",
                target_, pinned_ ? L"restored" : L"released");
            return;
        }

        // No physical frame is trustworthy. Keep the durable session in a
        // bounded recovery state with a reachable edge handle instead of
        // reporting expanded=true for an unreachable HWND.
        ClearExpandedPlacement();
        expandedRect_ = {};
        hoverPending_ = false;
        hoverStartedAt_ = 0;
        pinned_ = false;
        expandedWatch_.reset();
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        EnterGeometryRecovery(state.workArea, currentDpi());
        Log(L"Collapse animation rollback failed for %p; recovery indicator retained",
            target_);
        return;
    }

    // Expansion failure is recoverable by putting the HWND back at the
    // currently authoritative stowed position. If the rollback itself is
    // denied, keep the logical state collapsed only as a recovery state: the
    // next indicator click must retry Restore(), not start another animation
    // from an untracked frame.
    bool rolledBack = IsValidRect(state.previousStowedRect) &&
                      MoveTarget(state.previousStowedRect, L"expand animation rollback");
    if (!rolledBack && IsValidRect(state.source)) {
        rolledBack = MoveTarget(state.source, L"expand animation source rollback");
    }
    if (rolledBack) {
        ClearExpandedPlacement();
        expandedRect_ = {};
        hoverPending_ = false;
        pinned_ = false;
        expandedWatch_.reset();
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        ShowIndicator(stowedRect_, state.workArea, currentDpi());
        if (GetForegroundWindow() == target_) {
            const bool focusReturned = ReturnFocus();
            Log(L"Failed expand focus handoff for %p; focus %ls", target_,
                focusReturned ? L"returned" :
                    (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
        }
        Log(L"Expand animation could not land for %p; kept window stowed", target_);
        return;
    }

    // If both rollback moves are denied, the HWND may still be visible at an
    // animation midpoint. Do not label that physical window as collapsed: the
    // next timer tick would then start a second transition from an untracked
    // frame and the indicator would appear detached. Keep it as an expanded,
    // unpinned recovery state when the frame is reachable.
    RECT actual{};
    if (GetWindowRectChecked(target_, actual) && IsReachableOnAnyMonitor(actual)) {
        placement_ = Placement::expanded;
        expandedRect_ = actual;
        hoverPending_ = false;
        hoverStartedAt_ = 0;
        pinned_ = false;
        expandedWatch_.begin(false, NowSeconds(), kRevealGraceSeconds,
                             static_cast<double>(config_.collapseDwellMs) / 1000.0);
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        pinControl_.Hide();
        ShowIndicator(stowedRect_, state.workArea, currentDpi());
        Log(L"Expand animation rollback failed for %p; retained visible recovery frame", target_);
        return;
    }

    ClearExpandedPlacement();
    expandedRect_ = {};
    hoverPending_ = false;
    pinned_ = false;
    expandedWatch_.reset();
    indicator_.SetPinned(false);
    pinControl_.SetPinned(false);
    EnterGeometryRecovery(state.workArea, currentDpi());
    if (GetForegroundWindow() == target_) {
        const bool focusReturned = ReturnFocus();
        Log(L"Failed expand focus handoff for %p; focus %ls", target_,
            focusReturned ? L"returned" :
                (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
    }
    Log(L"Expand animation rollback failed and current frame was unavailable for %p; "
        L"recovery indicator retained", target_);
}

bool WindowController::TickAnimation() {
    if (!animation_.has_value()) return false;
    const AnimationState state = *animation_;
    if (!IsAnimationCurrent(state)) return false;
    if (!HasValidTarget()) {
        HandleAnimationFailure(state);
        return false;
    }

    const double now = NowSeconds();
    const double duration = state.durationSeconds;
    const double normalized = duration <= 0.0
        ? 1.0
        : std::clamp((now - state.startedAt) / duration,
                     0.0, 1.0);
    // Do not write an eased frame at the deadline and then write the target a
    // second time. The final write is the commit boundary; making it explicit
    // avoids a one-tick rounded midpoint when the timer lands exactly on the
    // animation deadline and guarantees the verified endpoint owns the state
    // transition.
    if (normalized >= 1.0) {
        if (!MoveTarget(state.target, L"animation final verification")) {
            HandleAnimationFailure(state);
            return false;
        }
        FinishAnimation(state);
        return true;
    }
    const double progress = ledge::core::animationProgress(state.animationStyle, normalized);
    const RECT frame = BlendRect(state.source, state.target, std::clamp(progress, 0.0, 1.0));
    RememberAuthoredMove(frame);
    if (!SetWindowPos(target_, nullptr, frame.left, frame.top,
                      frame.right - frame.left, frame.bottom - frame.top, kMoveFlags)) {
        Log(L"SetWindowPos(animation frame) failed for %p: %lu", target_, GetLastError());
        if (MoveTarget(state.target, L"animation final fallback")) {
            FinishAnimation(state);
        } else {
            HandleAnimationFailure(state);
        }
        return false;
    }

    return true;
}

void WindowController::CancelAnimation() noexcept {
    animation_.reset();
    ++animationGeneration_;
    if (animationGeneration_ == 0) ++animationGeneration_;
}

}  // namespace ledge::native

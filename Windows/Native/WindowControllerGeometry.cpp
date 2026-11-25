// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for stowed-geometry audit, display settling and RepositionStowed
// [POS]: re-homes a stowed window after display, DPI or work-area changes
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

bool WindowController::AuditStowedGeometry() {
    if (!IsStowed() || (IsExpandedPlacement() && geometryRestoreRetryAt_ == 0) ||
        userMoveInProgress_ || !HasValidTarget() ||
        IsIconic(target_)) {
        return true;
    }

    // A suspended target owns the monitor. Its frame is not evidence of an
    // external move and must never be corrected or counted as a fight.
    if (TargetOwnsMonitor() || maximizedSuspended_) return true;

    // StartAnimatedMove publishes the logical destination before the HWND has
    // reached it. Never interpret an animation midpoint as an external move.
    if (animation_.has_value()) return true;

    const ULONGLONG now = GetTickCount64();
    if (geometryRestoreRetryAt_ != 0) {
        if (now < geometryRestoreRetryAt_) return false;
        return ReleaseAfterGeometryFailure(stowedRect_);
    }
    const bool systemSettled = now >= geometrySettlingUntil_;
    // Keep auditing at the normal cadence even while the display topology is
    // settling. AuditStowedGeometry() may correct an intermediate frame, but
    // it deliberately does not count that correction as external intent until
    // the settling deadline has elapsed.
    stowedGeometryAuditAt_ = now + kStowedGeometryAuditIntervalMs;
    RECT actual{};
    if (!GetWindowRectChecked(target_, actual)) {
        return true;
    }
    if (MatchesRect(actual, stowedRect_)) {
        // A clean audit is a new geometry baseline. This is important after a
        // compositor/DPI burst: a single successful correction must not leak
        // into the next independent drift decision.
        geometryUnresolvedRounds_ = 0;
        geometryCorrectionFights_ = 0;
        geometryCorrectionPending_ = false;
        return true;
    }

    // A target may resize itself while hidden (DPI/font/layout changes). If
    // its frame is still anchored to the managed edge, recompute the
    // collapsed origin from the observed size instead of surrendering the
    // session as if the user had dragged it back into the desktop.
    const HMONITOR monitor = MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    const bool sizeChanged = actual.right - actual.left != stowedRect_.right - stowedRect_.left ||
                             actual.bottom - actual.top != stowedRect_.bottom - stowedRect_.top;
    const bool resizedAtManagedEdge = sizeChanged && monitor && GetMonitorInfoW(monitor, &info) &&
                                      IsNearManagedEdge(actual, info.rcWork, edge_);
    if (resizedAtManagedEdge) {
        Log(L"Managed target %p resized at its stowed edge; recomputing hidden geometry",
            target_);
        const bool corrected = RepositionStowed(!systemSettled);
        geometryCorrectionPending_ = corrected;
        if (corrected) return true;
        Log(L"Managed target %p could not rehome its resized stowed frame; entering bounded audit",
            target_);
    }

    // During settling, the OS and the target application can both publish
    // intermediate frames. Correct the geometry if possible, but do not count
    // that correction as evidence of external intent.
    if (!systemSettled) {
        const bool corrected = RepositionStowed(true);
        geometryCorrectionPending_ = corrected;
        return true;
    }

    ++geometryUnresolvedRounds_;
    if (geometryCorrectionPending_) {
        ++geometryCorrectionFights_;
    }
    geometryCorrectionPending_ = false;

    const bool placedOnScreen = IsPlacedOnScreenOnAnyMonitor(actual);
    if (placedOnScreen && geometryCorrectionFights_ >= kMinimumGeometryCorrectionFights) {
        if (IsReachableOnAnyMonitor(actual)) {
            Log(L"Managed target %p remained on-screen after %d geometry corrections; "
                L"releasing at external frame", target_, geometryCorrectionFights_);
            return ReleaseInPlace(actual);
        }
        return ReleaseAfterGeometryFailure(actual);
    }

    if (geometryUnresolvedRounds_ > kMaximumGeometryUnresolvedRounds) {
        if (placedOnScreen && IsReachableOnAnyMonitor(actual)) {
            Log(L"Managed target %p remained unresolved for %d geometry audits; "
                L"releasing at external frame", target_, geometryUnresolvedRounds_);
            return ReleaseInPlace(actual);
        }
        return ReleaseAfterGeometryFailure(actual);
    }

    const bool corrected = RepositionStowed(false);
    geometryCorrectionPending_ = corrected;
    if (corrected) {
        Log(L"Managed target %p left its stowed frame; correction reissued "
            L"(round %d, fights %d)", target_, geometryUnresolvedRounds_,
            geometryCorrectionFights_);
        return true;
    }

    // Keep the durable rescue identity for an unreachable external move, and
    // leave a visible recovery handle. Hiding both surfaces here strands the
    // target at an unknown frame: the next explicit click is the only safe way
    // to retry ResolveRestoreRect()/MoveTarget().
    EnterGeometryRecovery(info.rcWork,
                          targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_);
    Log(L"Managed target %p left its stowed frame to an unreachable frame; "
        L"retained rescue state and recovery indicator", target_);
    return false;
}

void WindowController::BeginGeometrySettling(ULONGLONG until) noexcept {
    if (until > geometrySettlingUntil_) geometrySettlingUntil_ = until;
    if (IsStowed() && (stowedGeometryAuditAt_ == 0 ||
                    stowedGeometryAuditAt_ > GetTickCount64())) {
        // Keep the audit cadence alive during settling. Placement retries use
        // the deadline below, while geometry audits are allowed to re-home a
        // stowed window without treating the correction as user intent.
        stowedGeometryAuditAt_ = GetTickCount64();
    }
    if (repositionRecoveryPending_ && repositionRetryAt_ < geometrySettlingUntil_) {
        repositionRetryAt_ = geometrySettlingUntil_;
    }
    if (dpiRetryAt_ != 0 && dpiRetryAt_ < geometrySettlingUntil_) {
        dpiRetryAt_ = geometrySettlingUntil_;
    }
}

bool WindowController::RepositionStowed(bool allowDuringSettling) {
    if (!HasValidTarget()) return false;
    if (maximizedSuspended_) return true;
    // Display/DPI callbacks can beat Tick's maximize observation. Do not
    // persist a maximized frame as managed geometry or move it off-screen.
    if (!userMoveInProgress_ && !IsIconic(target_) && TargetOwnsMonitor()) {
        SuspendMaximizedTarget();
        return true;
    }
    if (geometryRestoreRetryAt_ != 0) return false;
    const ULONGLONG now = GetTickCount64();
    if (now < geometrySettlingUntil_ && !allowDuringSettling) {
        // Keep this invariant at the callee boundary as well: a future caller
        // must not be able to bypass the settling barrier accidentally.
        stowedGeometryAuditAt_ = std::max(stowedGeometryAuditAt_,
                                          geometrySettlingUntil_);
        ScheduleRepositionRetry();
        return false;
    }
    if (userMoveInProgress_) {
        // Display/DPI notifications are allowed to arrive while the user is
        // dragging. The move-size end event owns that geometry decision; a
        // rehome here would visibly fight the pointer and can misclassify the
        // final drop.
        Log(L"Deferring stowed rehome for %p while user move/size is active", target_);
        ScheduleRepositionRetry();
        return false;
    }
    // Display/DPI changes are an external geometry authority. Finish the
    // current logical transition at the next authoritative placement instead
    // of letting a stale animation frame fight the new monitor work area.
    const std::optional<AnimationState> interruptedAnimation = animation_;
    const bool stowInFlight = animation_.has_value() &&
                              animation_->kind == AnimationKind::stowing;
    const bool expandInFlight = animation_.has_value() &&
                                animation_->kind == AnimationKind::expanding;
    const bool collapseInFlight = animation_.has_value() &&
                                  animation_->kind == AnimationKind::collapsing;
    const bool interruptedAfterReveal = animation_.has_value() && animation_->afterReveal;
    const bool minimized = IsIconic(target_);
    if (minimized && minimizedPlacementRetryPending_) return false;
    if (minimized && !minimizedRevealQueued_) {
        // Display/DPI notifications can beat the next regular timer tick.
        // Capture the stable placement or transition intent before cancelling
        // the animation below.
        HandleMinimizedTarget();
        // HandleMinimizedTarget() can release the session immediately after a
        // successful rescue. Do not continue this rehome pass with the HWND
        // and stowed geometry already cleared.
        if (!IsStowed() || !target_) return true;
        // A failed rescue can enter geometry recovery without a placement
        // retry. Do not install minimize suspension below: it would block
        // Tick() before the geometry restore retry can run after unminimize.
        if (minimizedPlacementRetryPending_ || geometryRestoreRetryAt_ != 0) return false;
    }

    HMONITOR monitor = minimized
        ? MonitorFromRect(&stowedRect_, MONITOR_DEFAULTTONEAREST)
        : MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
    if (!monitor) monitor = MonitorFromRect(&originalRect_, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        Log(L"GetMonitorInfoW(reposition) failed for %p: %lu", target_, GetLastError());
        ScheduleRepositionRetry();
        return false;
    }

    // A stowed frame can straddle a monitor seam by only its visual peek. Use
    // the durable accepted display identity for collapsed/minimized geometry;
    // the visible expanded frame remains attributed from its live HWND.
    if (!IsExpandedPlacement()) {
        const HMONITOR acceptedMonitor = AcceptedStowedMonitor();
        if (acceptedMonitor != nullptr && acceptedMonitor != monitor) {
            monitor = acceptedMonitor;
            if (!GetMonitorInfoW(monitor, &info)) {
                Log(L"GetMonitorInfoW(accepted reposition) failed for %p: %lu",
                    target_, GetLastError());
                ScheduleRepositionRetry();
                return false;
            }
        }
    }

    RECT current{};
    const RECT basis = [&] {
        if (!minimized && GetWindowRectChecked(target_, current)) return current;
        if (IsValidRect(originalRect_)) return originalRect_;
        return stowedRect_;
    }();
    if (!IsValidRect(basis)) {
        Log(L"No valid geometry basis for repositioning %p", target_);
        ScheduleRepositionRetry();
        return false;
    }

    const long long width64 = static_cast<long long>(basis.right) - basis.left;
    const long long height64 = static_cast<long long>(basis.bottom) - basis.top;
    if (width64 <= 0 || height64 <= 0 || width64 > INT_MAX || height64 > INT_MAX) {
        Log(L"Observed physical dimensions are outside Win32 bounds for %p", target_);
        ScheduleRepositionRetry();
        return false;
    }
    const int width = static_cast<int>(width64);
    const int height = static_cast<int>(height64);
    const RECT previousOriginal = originalRect_;
    RECT candidateOriginal = previousOriginal;
    const long long previousWidth64 = IsValidRect(previousOriginal)
        ? static_cast<long long>(previousOriginal.right) - previousOriginal.left : 0;
    const long long previousHeight64 = IsValidRect(previousOriginal)
        ? static_cast<long long>(previousOriginal.bottom) - previousOriginal.top : 0;
    const bool acceptedPhysicalSizeChanged = !minimized && IsValidRect(previousOriginal) &&
        (width64 != previousWidth64 || height64 != previousHeight64);
    if (acceptedPhysicalSizeChanged &&
        !BuildAcceptedPhysicalRect(previousOriginal, basis, candidateOriginal)) {
        Log(L"Observed physical size cannot be accepted for %p", target_);
        ScheduleRepositionRetry();
        return false;
    }
    const ledge::core::ScreenBox screen{ToCoreRect(info.rcMonitor), ToCoreRect(info.rcWork)};
    const ledge::core::Point stowedOrigin = ledge::core::collapsedOrigin(
        edge_, ToCoreRect(basis), screen);
    RECT nextStowed{};
    if (!BuildRect(stowedOrigin, width, height, nextStowed)) {
        Log(L"Computed reposition RECT is outside Win32 bounds for %p", target_);
        ScheduleRepositionRetry();
        return false;
    }

    // StartAnimatedMove publishes the destination as the logical expanded
    // frame while an expansion is running. A display/DPI change must not
    // mistake that transient flag for a stable expanded state: rehome to the
    // current edge first, then replay the expansion from the new stowed frame.
    const bool rehomeExpanded = IsExpandedPlacement() && !collapseInFlight && !expandInFlight;
    RECT nextExpanded{};
    // Keep a current-monitor expanded fallback even while a collapse is in
    // flight. If replacing the collapsed geometry later fails, recovering to
    // an old display's expanded RECT can put the target back on a monitor that
    // no longer exists.
    if (IsExpandedPlacement()) {
        const ledge::core::Point expandedOrigin = ledge::core::expandedOrigin(
            edge_, ToCoreRect(basis), ToCoreRect(info.rcWork));
        if (!BuildRect(expandedOrigin, width, height, nextExpanded)) {
            Log(L"Computed expanded reposition RECT is outside Win32 bounds for %p", target_);
            ScheduleRepositionRetry();
            return false;
        }
    }

    const auto previousRecord = rescueRecord_;
    std::optional<ledge::core::RescueRecord> replacementRecord;
    const UINT windowDpi = GetDpiForWindow(target_);
    const UINT dpi = windowDpi == 0
        ? (targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_) : windowDpi;
    enum class RescueRollbackResult { restoredPrevious, retainedReplacement, unknown };
    const auto rollbackTarget = [&]() {
        if (interruptedAnimation.has_value() || !IsValidRect(current)) return false;
        return MoveTarget(current, L"reposition rollback");
    };
    const auto rollbackRescue = [&](bool physicalRollbackSucceeded) -> RescueRollbackResult {
        // If the HWND could not be verified back at the old frame, the new
        // rescue remains the safest current-topology recovery authority.
        if (!physicalRollbackSucceeded && replacementRecord.has_value()) {
            rescueRecord_ = *replacementRecord;
            return RescueRollbackResult::retainedReplacement;
        }

        if (previousRecord.has_value()) {
            auto rollback = *previousRecord;
            const std::int64_t now = UnixNow();
            rollback.updatedAt = now;
            if (rescueStore_.upsert(rollback, now)) {
                rescueRecord_ = std::move(rollback);
                return RescueRollbackResult::restoredPrevious;
            }
            ScheduleRescueRollback(rollback);
            Log(L"Rescue record rollback failed for %p; retry scheduled", target_);
            return RescueRollbackResult::unknown;
        }

        const auto expectedCurrent = rescueRecord_;
        if (RemoveCurrentRescue()) return RescueRollbackResult::restoredPrevious;
        rescueRollbackRemovalPending_ = true;
        rescueRollbackRemovalExpected_ = expectedCurrent;
        rescueRollbackRetryAt_ = GetTickCount64() + kRescueRollbackRetryDelayMs;
        return RescueRollbackResult::unknown;
    };
    const auto recoverInterruptedTransition = [&](RescueRollbackResult rescueResult) {
        if (!interruptedAnimation.has_value()) return;
        if (minimized) {
            HandleMinimizedTarget();
            return;
        }
        const bool replacementRescuePersisted =
            rescueResult == RescueRollbackResult::retainedReplacement;
        const auto persistRecoveryGeometry = [&](const RECT& stowed) {
            if (!PersistCurrentRescue(stowed, info.rcMonitor, info.rcWork, dpi)) {
                Log(L"Could not make interrupted transition recovery durable for %p", target_);
                return false;
            }
            return true;
        };
        const auto queueFocusReturn = [&] {
            repositionFocusReturnPending_ = true;
        };
        const auto queueExpandRetry = [&](bool afterReveal) {
            repositionExpandRetryPending_ = true;
            repositionExpandRetryAfterReveal_ =
                repositionExpandRetryAfterReveal_ || afterReveal;
        };
        const AnimationState& transition = *interruptedAnimation;
        if (transition.kind == AnimationKind::stowing) {
            // The current display topology is the authority after an
            // interruption. Never fall back to the pre-transition source,
            // which may be a visible expanded frame or a removed monitor.
            if (IsValidRect(nextStowed) &&
                MoveTarget(nextStowed, L"stow reposition rollback")) {
                stowedRect_ = nextStowed;
                if (persistRecoveryGeometry(stowedRect_)) {
                    CommitStowed(stowedRect_, info.rcWork);
                } else {
                    queueFocusReturn();
                    ClearExpandedPlacement();
                    expandedRect_ = {};
                    expandedWatch_.reset();
                    pinned_ = false;
                    indicator_.SetPinned(false);
                    pinControl_.SetPinned(false);
                    indicator_.Hide();
                    Log(L"Kept interrupted stow uncommitted for %p until rescue is durable",
                        target_);
                }
            } else {
                queueFocusReturn();
                indicator_.Hide();
                Log(L"Could not recover interrupted stow endpoint for %p; retry scheduled",
                    target_);
            }
            return;
        }
        if (transition.kind == AnimationKind::expanding) {
            // Rehome to the current monitor before replaying the user's
            // expansion intent. The old stowed RECT is not authoritative after
            // a display/DPI topology change.
            const RECT collapsed = nextStowed;
            if (IsValidRect(collapsed) && MoveTarget(collapsed, L"expand reposition rollback")) {
                stowedRect_ = collapsed;
                ClearExpandedPlacement();
                expandedRect_ = {};
                expandedWatch_.reset();
                pinned_ = false;
                indicator_.SetPinned(false);
                pinControl_.SetPinned(false);
                const bool rescueReady = persistRecoveryGeometry(stowedRect_);
                if (rescueReady) ShowIndicator(stowedRect_, info.rcWork, dpi);
                // Re-run the transition from an authoritative collapsed frame
                // instead of promoting an animation midpoint to stable expand.
                if (rescueReady) {
                    const bool replayed = Expand(transition.afterReveal);
                    if (!replayed && GetForegroundWindow() == target_) {
                        queueExpandRetry(transition.afterReveal);
                        const bool focusReturned = ReturnFocus();
                        Log(L"Interrupted expand replay failed for %p; focus %ls",
                            target_, focusReturned ? L"returned" :
                                (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
                    } else if (!replayed) {
                        queueExpandRetry(transition.afterReveal);
                    }
                } else {
                    queueExpandRetry(transition.afterReveal);
                    if (GetForegroundWindow() == target_) {
                        const bool focusReturned = ReturnFocus();
                        Log(L"Interrupted expand recovery is waiting for rescue durability for %p; focus %ls",
                            target_, focusReturned ? L"returned" :
                                (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
                    }
                    Log(L"Kept interrupted expansion collapsed for %p until rescue is durable",
                        target_);
                }
            } else {
                ClearExpandedPlacement();
                expandedRect_ = {};
                expandedWatch_.reset();
                indicator_.Hide();
                queueExpandRetry(transition.afterReveal);
                if (GetForegroundWindow() == target_) {
                    const bool focusReturned = ReturnFocus();
                    Log(L"Interrupted expand could not restore collapsed frame for %p; focus %ls",
                        target_, focusReturned ? L"returned" :
                            (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
                }
            }
            return;
        }
        const RECT expanded = replacementRescuePersisted ? nextExpanded
            : transition.previousExpandedRect;
        if (replacementRescuePersisted) {
            // The replacement rescue is authoritative when the display
            // topology changed. Keep the in-memory indicator anchor in
            // lockstep with the durable record even if physical recovery
            // below cannot be verified.
            stowedRect_ = nextStowed;
        } else if (IsValidRect(transition.previousStowedRect)) {
            stowedRect_ = transition.previousStowedRect;
        }
        RECT recoveredExpanded{};
        bool recoveredExpandedFrame = false;
        if (IsReachableOnAnyMonitor(expanded) &&
            MoveTarget(expanded, L"collapse reposition rollback")) {
            recoveredExpanded = expanded;
            recoveredExpandedFrame = true;
        } else {
            RECT actual{};
            if (GetWindowRectChecked(target_, actual) && IsReachableOnAnyMonitor(actual)) {
                recoveredExpanded = actual;
                recoveredExpandedFrame = true;
            }
        }
        if (recoveredExpandedFrame) {
            expandedRect_ = recoveredExpanded;
            const bool rescueReady = persistRecoveryGeometry(stowedRect_);
            if (!rescueReady) {
                // The HWND is already at a verified reachable expanded frame.
                // Keep the logical state aligned with that physical frame
                // even if the rescue write is temporarily denied. The next
                // rehome retry will make the same geometry durable; marking
                // this state collapsed here would make the indicator and the
                // actual window disagree.
                placement_ = Placement::expanded;
                hoverPending_ = false;
                hoverStartedAt_ = 0;
                pinned_ = transition.restorePinnedOnFailure;
                expandedWatch_.begin(false, NowSeconds(), kRevealGraceSeconds,
                                     static_cast<double>(config_.collapseDwellMs) / 1000.0);
                expandedWatch_.setPinned(pinned_);
                indicator_.SetPinned(pinned_);
                pinControl_.SetPinned(pinned_);
                pinControl_.Hide();
                if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
                    Log(L"Could not restore indicator while collapse recovery waits for rescue durability for %p",
                        target_);
                }
                Log(L"Kept interrupted collapse physically and logically expanded for %p until rescue is durable",
                    target_);
                return;
            }
            placement_ = Placement::expanded;
            hoverPending_ = false;
            hoverStartedAt_ = 0;
            pinned_ = transition.restorePinnedOnFailure;
            expandedWatch_.begin(false, NowSeconds(), kRevealGraceSeconds,
                                 static_cast<double>(config_.collapseDwellMs) / 1000.0);
            expandedWatch_.setPinned(pinned_);
            indicator_.SetPinned(pinned_);
            pinControl_.SetPinned(pinned_);
            pinControl_.Hide();
            if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
                Log(L"Could not restore indicator after interrupted collapse for %p", target_);
            }
        } else {
            // Never reuse the pre-transition expandedRect_: it may belong to
            // a removed monitor or to a stale animation generation.
            ClearExpandedPlacement();
            expandedRect_ = {};
            hoverPending_ = false;
            hoverStartedAt_ = 0;
            pinned_ = false;
            expandedWatch_.reset();
            indicator_.SetPinned(false);
            pinControl_.SetPinned(false);
            indicator_.Hide();
            Log(L"Could not recover a reachable expanded frame for %p; recovery remains collapsed",
                target_);
        }
    };
    // Keep an active transition alive until all replacement geometry has been
    // prepared. The old implementation cancelled first, then had several
    // geometry early-returns that could strand an expanding/collapsing HWND at
    // an animation midpoint with no watcher or completion path. Once the
    // replacement basis is valid, this is the single ownership handoff; every
    // later failure goes through rollback/recovery below.
    if (animation_.has_value()) CancelAnimation();
    // Publish the accepted physical size only at the durable transaction
    // boundary. All geometry preflight above remains observationally pure.
    originalRect_ = candidateOriginal;
    if (!PersistCurrentRescue(nextStowed, info.rcMonitor, info.rcWork, dpi)) {
        originalRect_ = previousOriginal;
        Log(L"Rescue record update failed; reposition cancelled for %p", target_);
        recoverInterruptedTransition(RescueRollbackResult::restoredPrevious);
        ScheduleRepositionRetry();
        return false;
    }
    replacementRecord = rescueRecord_;

    if (minimized) {
        // An iconic HWND exposes taskbar/icon geometry rather than its normal
        // frame. Update only the cached stowed geometry and rescue payload;
        // the real HWND is restored and moved on the next explicit reveal.
        // A session still here while minimized has a queued reveal
        // (minimizedRevealQueued_): it restores at the collapsed frame and
        // replays the expand from there.
        stowedRect_ = nextStowed;
        minimizedRestoreRect_ = nextStowed;
        minimizedRestoreRectValid_ = IsValidRect(nextStowed);
        indicator_.Hide();
        indicatorHiddenForMinimize_ = true;
        minimizedPlacementRetryPending_ = false;
        minimizedPlacementRetryDestination_ = {};
        minimizedPlacementRetryBasis_ = {};
        minimizedPlacementRetryCount_ = 0;
        minimizedPlacementRetryAt_ = 0;
        indicatorRecoveryPending_ = false;
        indicatorRetryAt_ = 0;
        if (windowDpi != 0) targetDpi_ = windowDpi;
        dpiRetryAt_ = 0;
        repositionRecoveryPending_ = false;
        repositionRetryAt_ = 0;
        Log(L"Refreshed minimized window entry %p after display settings changed", target_);
        return true;
    }

    if (rehomeExpanded) {
        if (!MoveTarget(nextExpanded, L"expanded reposition")) {
            const bool physicalRollbackSucceeded = rollbackTarget();
            const RescueRollbackResult rescueResult =
                rollbackRescue(physicalRollbackSucceeded);
            if (rescueResult != RescueRollbackResult::retainedReplacement) {
                originalRect_ = previousOriginal;
            }
            recoverInterruptedTransition(rescueResult);
            ScheduleRepositionRetry();
            return false;
        }
        stowedRect_ = nextStowed;
        expandedRect_ = nextExpanded;
        if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
            Log(L"Expanded indicator refresh failed for %p; retry scheduled", target_);
        }
    } else {
        if (!MoveTarget(nextStowed, L"reposition")) {
            const bool physicalRollbackSucceeded = rollbackTarget();
            const RescueRollbackResult rescueResult =
                rollbackRescue(physicalRollbackSucceeded);
            if (rescueResult != RescueRollbackResult::retainedReplacement) {
                originalRect_ = previousOriginal;
            }
            recoverInterruptedTransition(rescueResult);
            ScheduleRepositionRetry();
            return false;
        }
        stowedRect_ = nextStowed;
        if (collapseInFlight) {
            // Rehome completed the user's pending collapse intent. Commit the
            // logical state only after the replacement geometry is verified.
            CommitCollapsed(stowedRect_, info.rcWork);
        } else if (stowInFlight) {
            // Initial stow was already a durable managed transition. If a
            // display event takes ownership of it, finish the same commit
            // path after the replacement geometry is verified.
            repositionFocusReturnPending_ = false;
            CommitStowed(stowedRect_, info.rcWork);
        } else if (expandInFlight) {
            // An expansion was interrupted after its transient logical state
            // had been published. The current-monitor collapsed frame is the
            // only safe replay origin; do not commit an animation midpoint as
            // a stable expanded frame.
            ClearExpandedPlacement();
            expandedRect_ = {};
            hoverPending_ = false;
            hoverStartedAt_ = 0;
            expandedWatch_.reset();
            pinned_ = false;
            indicator_.SetPinned(false);
            pinControl_.SetPinned(false);
            repositionExpandRetryPending_ = true;
            repositionExpandRetryAfterReveal_ =
                repositionExpandRetryAfterReveal_ || interruptedAfterReveal;
            if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
                Log(L"Interrupted expansion rehome indicator refresh failed for %p; retry scheduled",
                    target_);
            }
        } else if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
            Log(L"Collapsed indicator refresh failed for %p; retry scheduled", target_);
        }
    }

    // A display/DPI interruption must not turn an original reveal request into
    // a silent collapse. Replay it only after the current-monitor stowed frame
    // and rescue record are both authoritative. If the replay itself cannot
    // start, keep the intent for the next scheduled rehome and return focus
    // if the target still owns it, including a hover-initiated expansion.
    if (repositionExpandRetryPending_) {
        const bool replayAfterReveal = repositionExpandRetryAfterReveal_;
        repositionExpandRetryPending_ = false;
        repositionExpandRetryAfterReveal_ = false;
        if (!Expand(replayAfterReveal)) {
            repositionExpandRetryPending_ = true;
            repositionExpandRetryAfterReveal_ = replayAfterReveal;
            if (GetForegroundWindow() == target_) {
                const bool focusReturned = ReturnFocus();
                Log(L"Repositioned expansion replay failed for %p; focus %ls",
                    target_, focusReturned ? L"returned" :
                        (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
            }
            ScheduleRepositionRetry();
            return false;
        }
    } else if (repositionFocusReturnPending_) {
        repositionFocusReturnPending_ = false;
        const bool focusReturned = ReturnFocus();
        Log(L"Reposition recovery focus return for %p; focus %ls", target_,
            focusReturned ? L"returned" :
                (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
    }

    if (windowDpi != 0) targetDpi_ = windowDpi;
    dpiRetryAt_ = 0;
    repositionRecoveryPending_ = false;
    repositionRetryAt_ = 0;
    Log(L"Repositioned stowed window %p after display settings changed", target_);
    return true;
}

}  // namespace ledge::native

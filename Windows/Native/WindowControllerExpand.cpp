// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for restore, toggle, pin, expand and collapse of a stowed target
// [POS]: moves between Placement::stowed and Placement::expanded; animation lives in WindowControllerMotion.cpp
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

bool WindowController::Restore(bool requestFocus) {
    if (!IsStowed() || !target_) return false;
    CancelAnimation();
    if (!IsWindow(target_)) {
        Log(L"Cannot restore destroyed target %p", target_);
        ClearStowedState();
        return false;
    }

    if (!HasValidTarget()) {
        bool identityConflict = false;
        if (!RepairTargetIdentityIfSafe(identityConflict)) {
            if (!identityConflict && target_ && IsWindow(target_)) {
                EnterGeometryRecovery(
                    RECT{}, targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_);
                Log(L"Cannot restore %p while its identity is temporarily unavailable; "
                    L"retaining takeover", target_);
                return false;
            }
            Log(L"Cannot restore %p because its process identity or stow marker changed",
                target_);
            ClearStowedState();
            return false;
        }
    }
    if (rescueRollbackPending_ || rescueRollbackRemovalPending_) {
        const bool rollbackSettled = RetryPendingRescueRollback();
        if (!rollbackSettled || rescueRollbackPending_ || rescueRollbackRemovalPending_) {
            if (rescueRollbackPending_ || rescueRollbackRemovalPending_) {
                Log(L"Restore of %p waits for rescue rollback persistence", target_);
                EnterGeometryRecovery(
                    RECT{}, targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_);
            } else {
                Log(L"Restore of %p cancelled because rescue rollback identity changed", target_);
                ClearStowedState();
            }
            return false;
        }
    }

    const bool restoredFromMinimize = IsIconic(target_);
    // An explicit give-back of a maximized window has to leave the maximize
    // state first: SetWindowPos() cannot move a maximized HWND, so without
    // this the restore would only rewrite its restore rect.
    const bool restoreToMaximize = stowedFromMaximize_;
    const bool restoredFromMaximize = !restoredFromMinimize &&
        (restoreToMaximize || IsZoomed(target_) != FALSE);
    const bool wasMaximizedSuspended = maximizedSuspended_;
    const UINT recoveryDpi =
        targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_;
    const auto failWithGeometryRecovery = [&](const wchar_t* reason) {
        EnterGeometryRecovery(RECT{}, recoveryDpi);
        Log(L"Restore failed for %p (%ls); recovery indicator retained", target_, reason);
        return false;
    };
    if (maximizedSuspended_ || minimizedRevealQueued_ ||
        indicatorHiddenForMinimize_) {
        // An explicit "put back" command owns the transition and must not be
        // overwritten by the suspended-placement reconciliation on the next
        // tick if SetWindowPos later fails. This also covers the short window
        // between Windows restoring the HWND and the next controller tick.
        minimizedRevealQueued_ = false;
        minimizedRestoreRect_ = {};
        minimizedRestoreRectValid_ = false;
        minimizedAfterReveal_ = false;
        minimizedWasPinned_ = false;
        indicatorHiddenForMinimize_ = false;
        indicatorRetryAt_ = 0;
        minimizedExpandRetryPending_ = false;
        minimizedExpandRetryAfterReveal_ = false;
        minimizedExpandRetryCount_ = 0;
        minimizedPlacementRetryPending_ = false;
        minimizedPlacementRetryDestination_ = {};
        minimizedPlacementRetryBasis_ = {};
        minimizedPlacementRetryCount_ = 0;
        minimizedPlacementRetryAt_ = 0;
    }
    if (restoredFromMaximize && !LeaveMaximizeState()) {
        maximizedSuspended_ = wasMaximizedSuspended || IsZoomed(target_) != FALSE;
        return failWithGeometryRecovery(L"leave maximize");
    }
    maximizedSuspended_ = false;
    if (restoredFromMinimize) {
        ShowWindow(target_, SW_RESTORE);
        if (IsIconic(target_)) {
            return failWithGeometryRecovery(L"SW_RESTORE");
        }
    }
    if (!IsWindowVisible(target_)) {
        ShowWindow(target_, SW_SHOWNOACTIVATE);
        if (!IsWindowVisible(target_)) {
            return failWithGeometryRecovery(L"SW_SHOWNOACTIVATE");
        }
    }
    RECT restoreRect{};
    if (!ResolveRestoreRect(restoreRect)) {
        return failWithGeometryRecovery(L"resolve restore rect");
    }
    if (!MoveTarget(restoreRect, L"restore")) {
        return failWithGeometryRecovery(L"move target");
    }

    HWND restored = target_;
    // SetWindowPos readback alone is not a rescue: the target may hide or
    // minimize itself while handling that move. Use the same verified live
    // release as a user drag, including marker-before-record cleanup.
    const bool rescueRemoved = ReleaseInPlace(restoreRect);
    if (IsStowed()) return failWithGeometryRecovery(L"verified release");
    // The stow had to leave the maximize state to be able to move the window;
    // give the user's state back now that the geometry is verified. ReleaseInPlace
    // cleared the session (target_ is null again), so this runs on the handle
    // saved before the release - Ledge dropped the session, not the window.
    if (restoreToMaximize) {
        ShowWindow(restored, SW_MAXIMIZE);
        if (!IsZoomed(restored)) {
            Log(L"Could not restore the maximize state of %p", restored);
        }
    }
    const bool focusSucceeded = !requestFocus ||
        (HandOffForeground(restored, nullptr) && GetForegroundWindow() == restored);
    Log(L"Restored geometry for %p; focus %ls%ls", restored,
        requestFocus ? (focusSucceeded ? L"handoff succeeded" : L"handoff denied")
                     : L"preserved",
        rescueRemoved ? L"" : L"; rescue cleanup pending");
    return rescueRemoved;
}

bool WindowController::ToggleIndicator() {
    if (!IsStowed()) return false;
    if (maximizedSuspended_) {
        // A tray row, a reveal hotkey, or the taskbar toggle asked for this
        // window while it is maximized. Leaving the maximize state is the
        // explicit command's decision (hover and foreground arrival never
        // un-maximize), and afterwards the toggle keeps its normal meaning:
        // an expanded placement is already visible, a collapsed one is
        // revealed from its edge. Returning false here would leave the
        // affordance dead and, on the taskbar path, silently retarget the
        // click at the shell.
        if (!LeaveMaximizeState()) return false;
        if (!ResumeMaximizedTarget()) return false;
        return IsExpandedPlacement() ? true : Expand(true);
    }
    if (animation_.has_value()) {
        if (animation_->kind == AnimationKind::stowing) return Restore();
        if (animation_->kind == AnimationKind::collapsing) return Expand(true);
        return Collapse();
    }
    if (IsExpandedPlacement()) {
        // A click on the indicator is an explicit collapse request. Pinning
        // only suppresses automatic collapse; it must not make the control
        // impossible to close. CollapseExplicitly temporarily releases the
        // pin and restores it only if the async move fails.
        return CollapseExplicitly();
    }
    return Expand(true);
}

bool WindowController::ToggleTaskbar() {
    if (!IsStowed()) return false;
    // Mouse-down outside the target can start watcher collapse before Explorer
    // dispatches the semantic click. IsExpandedPlacement() stays true until collapse lands;
    // unlike an indicator click, this explicit hide must not reverse that move.
    if (IsExpandedPlacement() && !maximizedSuspended_) return CollapseExplicitly();
    return ToggleIndicator();
}

void WindowController::HandleIndicatorClick() {
    if (!IsStowed()) return;
    if (animation_.has_value()) {
        if (animation_->kind == AnimationKind::stowing) {
            Restore();
        } else if (animation_->kind == AnimationKind::collapsing) {
            Expand(true);
        } else {
            CollapseExplicitly();
        }
        return;
    }
    if (IsExpandedPlacement()) {
        indicatorHoverLocked_ = true;
        CollapseExplicitly();
        return;
    }
    Expand(true);
}

bool WindowController::TogglePinned() {
    if (maximizedSuspended_ || !IsExpandedPlacement() || animation_.has_value() || userMoveInProgress_ ||
        geometryRestoreRetryAt_ != 0 || !HasValidTarget() || IsIconic(target_) ||
        !IsWindowVisible(target_)) return false;
    pinned_ = !pinned_;
    expandedWatch_.setPinned(pinned_);
    indicator_.SetPinned(pinned_);
    pinControl_.SetPinned(pinned_);
    Log(L"%ls expanded %p", pinned_ ? L"Pinned" : L"Unpinned", target_);
    return true;
}

bool WindowController::CollapseExplicitly() {
    // A maximized HWND ignores a collapse move: the window would stay at the
    // monitor frame while the session claimed to be collapsed. The explicit
    // toggle path leaves the maximize state first.
    if (maximizedSuspended_ || !IsExpandedPlacement()) return false;

    const bool wasPinned = pinned_;
    if (wasPinned) {
        // Sibling collapse is an explicit coordinator action. Temporarily
        // release the pin so Collapse() can enforce the one-expanded-per-edge
        // invariant used by the macOS coordinator.
        pinned_ = false;
        expandedWatch_.setPinned(false);
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
    }

    const bool collapsed = Collapse(wasPinned);
    if (!collapsed && wasPinned) {
        pinned_ = true;
        expandedWatch_.setPinned(true);
        indicator_.SetPinned(true);
        pinControl_.SetPinned(true);
    }
    return collapsed;
}

bool WindowController::Expand(bool afterReveal) {
    // A maximized target is not revealable: hover must never un-maximize the
    // user's window, and the explicit reveal path goes through
    // ToggleIndicator(), which owns leaving the maximize state.
    if (maximizedSuspended_) return false;
    if (geometryRestoreRetryAt_ != 0) return afterReveal ? Restore() : false;
    if (IsExpandedPlacement() && animation_.has_value() &&
        animation_->kind == AnimationKind::expanding) {
        return true;
    }
    if (IsExpandedPlacement() && !animation_.has_value()) return true;
    if (!HasValidTarget()) {
        bool identityConflict = false;
        if (!RepairTargetIdentityIfSafe(identityConflict)) {
            if (!identityConflict && target_ && IsWindow(target_)) {
                EnterGeometryRecovery(
                    RECT{}, targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_);
                Log(L"Cannot expand %p while its identity is temporarily unavailable; "
                    L"retaining takeover", target_);
                return false;
            }
            ClearStowedState();
            return false;
        }
    }

    // A reveal during the macOS-compatible focus verification window owns
    // focus again. Do not let a queued collapse handoff fire after expansion.
    focusReturnPending_ = false;
    focusReturnRetryAt_ = 0;
    focusReturnRetryCount_ = 0;

    // GetWindowRect for an iconic HWND describes the taskbar/icon placement,
    // not the managed window. A hover reveal must not undo a user minimize;
    // restore only for an explicit reveal path, then verify normal geometry.
    const bool restoredFromMinimize = IsIconic(target_);
    if (restoredFromMinimize) {
        if (!afterReveal) return false;
        ShowWindow(target_, SW_RESTORE);
        if (IsIconic(target_)) {
            Log(L"ShowWindow(SW_RESTORE) did not restore managed target %p", target_);
            return false;
        }
    }
    if (!IsWindowVisible(target_)) {
        ShowWindow(target_, SW_SHOWNOACTIVATE);
        if (!IsWindowVisible(target_)) {
            Log(L"ShowWindow(SW_SHOWNOACTIVATE) did not show managed target %p", target_);
            return false;
        }
    }

    HMONITOR monitor = AcceptedStowedMonitor();
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        Log(L"GetMonitorInfoW(expand) failed for %p: %lu", target_, GetLastError());
        return false;
    }

    if (restoredFromMinimize) {
        // Minimized windows intentionally hide their indicator. An explicit
        // reveal is the one path that reopens the entry before the movement
        // animation starts, matching the macOS reveal contract.
        indicatorHiddenForMinimize_ = false;
        const UINT dpi = GetDpiForWindow(target_);
        if (!ShowIndicator(stowedRect_, info.rcWork,
                           dpi == 0 ? (targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_)
                                    : dpi)) {
            Log(L"Indicator refresh after minimized reveal failed for %p; retry scheduled",
                target_);
        }
    }

    const ledge::core::Rect frame = ToCoreRect(originalRect_);
    const ledge::core::Point origin = ledge::core::expandedOrigin(
        edge_, frame, ToCoreRect(info.rcWork));
    RECT destination{};
    if (!BuildRect(origin, originalRect_.right - originalRect_.left,
                   originalRect_.bottom - originalRect_.top, destination)) {
        Log(L"Computed expand RECT is outside Win32 bounds for %p", target_);
        return false;
    }

    if (focusReturnWindow_ == target_ ||
        !IsUsableTarget(focusReturnWindow_, ownMessageWindow_, indicator_.hwnd())) {
        const auto candidates = FindFocusCandidates(
            target_, ownMessageWindow_, indicator_.hwnd(), targetProcessId_);
        focusReturnWindow_ = candidates.empty() ? nullptr : candidates.front();
    }

    RECT current{};
    if (!GetWindowRectChecked(target_, current)) return false;

    // macOS activates the managed application before the reveal animation so
    // keyboard focus and the visual movement arrive as one interaction. Keep
    // focus handoff advisory: Windows may deny SetForegroundWindow because of
    // foreground-lock policy, but that must not prevent the geometry change.
    // afterReveal controls release/grace tracking, NOT activation: committed
    // hover expansion activates too, while input still belongs to the rail.
    const bool focusSucceeded = ActivateTargetForReveal(target_);
    Log(L"Pre-activated managed target %p before expand; focus %ls", target_,
        focusSucceeded ? L"handoff succeeded" : L"handoff denied");

    if (config_.slideDurationMs <= 0 || MatchesRect(current, destination)) {
        CancelAnimation();
        if (!MoveTarget(destination, L"expand")) {
            const bool ownedFocus = GetForegroundWindow() == target_;
            const bool focusReturned = ownedFocus && ReturnFocus();
            Log(L"Expand geometry failed for %p; focus %ls", target_,
                !ownedFocus ? L"unchanged" :
                    (focusReturned ? L"returned" :
                        (focusReturnPending_ ? L"handoff pending" : L"handoff denied")));
            return false;
        }
        CommitExpanded(destination, info.rcWork, afterReveal);
        return true;
    }
    const bool started = StartAnimatedMove(destination, info.rcWork, AnimationKind::expanding,
                                            afterReveal, rescueRecord_);
    if (!started && GetForegroundWindow() == target_) {
        const bool focusReturned = ReturnFocus();
        Log(L"Expand animation could not start for %p; focus %ls", target_,
            focusReturned ? L"returned" :
                (focusReturnPending_ ? L"handoff pending" : L"handoff denied"));
    }
    return started;
}

bool WindowController::Collapse(bool restorePinnedOnFailure) {
    if (maximizedSuspended_) return false;
    if (geometryRestoreRetryAt_ != 0) return false;
    if (!IsExpandedPlacement() || !HasValidTarget()) return false;
    if (animation_.has_value() && animation_->kind == AnimationKind::collapsing) return true;
    if (pinned_) return false;
    if (IsIconic(target_)) {
        HandleMinimizedTarget();
        return false;
    }

    RECT current{};
    if (!GetWindowRectChecked(target_, current)) return false;
    const ledge::core::Rect frame = ToCoreRect(current);
    HMONITOR monitor = AcceptedStowedMonitor();
    if (!monitor) {
        monitor = MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
    }
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        Log(L"GetMonitorInfoW(collapse) failed for %p: %lu", target_, GetLastError());
        return false;
    }

    const ledge::core::Point origin = ledge::core::collapsedOrigin(
        edge_, frame, {ToCoreRect(info.rcMonitor), ToCoreRect(info.rcWork)});
    RECT destination{};
    if (!BuildRect(origin, current.right - current.left, current.bottom - current.top,
                   destination)) {
        Log(L"Computed collapse RECT is outside Win32 bounds for %p", target_);
        return false;
    }

    const auto previousRecord = rescueRecord_;
    const UINT dpi = GetDpiForWindow(target_);
    if (!PersistCurrentRescue(destination, info.rcMonitor, info.rcWork, dpi)) {
        Log(L"Rescue record update failed; collapse cancelled for %p", target_);
        return false;
    }
    if (config_.slideDurationMs > 0 && !MatchesRect(current, destination)) {
        if (StartAnimatedMove(destination, info.rcWork, AnimationKind::collapsing, false,
                              previousRecord, restorePinnedOnFailure)) {
            return true;
        }
        // StartAnimatedMove only fails before it changes the HWND. Restore the
        // previous rescue payload before returning to the caller.
        if (!RestorePreviousRescue(previousRecord)) {
            Log(L"Rescue record rollback/removal remains pending for %p", target_);
        }
        return false;
    }

    if (!MoveTarget(destination, L"collapse")) {
        if (!RestorePreviousRescue(previousRecord)) {
            Log(L"Rescue record rollback/removal remains pending for %p", target_);
        }
        return false;
    }

    CancelAnimation();
    CommitCollapsed(destination, info.rcWork);
    return true;
}

void WindowController::HandleIndicatorHover(bool entering) {
    if (!IsStowed() || IsExpandedPlacement()) return;
    if (!entering) {
        hoverPending_ = false;
        hoverStartedAt_ = 0;
        return;
    }
    if (indicatorHoverLocked_) return;
    if (!hoverPending_) {
        hoverPending_ = true;
        hoverStartedAt_ = NowSeconds();
    }
}

void WindowController::HandleIndicatorPointerExited() {
    if (!IsStowed() || IsExpandedPlacement()) return;
    // macOS clears the click-to-collapse lock only when the pointer leaves the
    // indicator host, not when it merely crosses from the tab into a
    // transparent part of the host. Keep the two transitions separate.
    indicatorHoverLocked_ = false;
}

void WindowController::HandleMoveSizeStarted(HWND target, ULONG_PTR eventToken,
                                             bool isMouseDrag) {
    target = TopLevelWindow(target);
    if (!IsStowed() || target != target_) return;
    if (eventToken != 0 && !MatchesEventToken(target, eventToken)) {
        Log(L"Ignoring move/size start for stale session on HWND %p", target);
        return;
    }
    if (userMoveInProgress_) return;
    // Stow/expand/collapse publish their logical state before every geometry
    // write. Windows and some applications can echo those writes through
    // EVENT_SYSTEM_MOVESIZESTART/END, occasionally while the initiating mouse
    // button is still down. A collapsed or transitioning surface is not
    // physically available for a user move, so such an event must never be
    // allowed to release the takeover.
    if (!IsExpandedPlacement() || animation_.has_value() || geometryRestoreRetryAt_ != 0) {
        Log(L"Ignoring move/size start during Ledge-managed geometry for HWND %p", target);
        return;
    }
    if (IsMatchingAuthoredMove(isMouseDrag)) {
        Log(L"Ignoring move/size start caused by Ledge geometry write for HWND %p", target);
        return;
    }

    // A user drag must win over a timer-driven transition. If Windows restored
    // an iconic target just before this event, its cached minimize placement is
    // no longer authoritative; the pointer's final frame owns the decision.
    CancelMinimizedSuspensionForUserMove();
    CancelMaximizedSuspensionForUserMove();

    // The final position is reconciled on MOVESIZEEND, where we either release
    // or re-stow it.
    userMoveInProgress_ = true;
    userMoveStartedAt_ = GetTickCount64();
    // EVENT_SYSTEM_MOVESIZESTART is also emitted for the keyboard Move/Size
    // loop. That loop has no pressed mouse button, so a pointer-release
    // watchdog must not steal ownership from an active keyboard operation.
    userMoveIsMouseDrag_ = isMouseDrag;
    userMoveStartValid_ = GetWindowRectChecked(target_, userMoveStartRect_);
    CancelAnimation();
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    indicatorHoverLocked_ = false;
    // The edge rail is a representation of the old managed placement. Hide it
    // for the duration of a real user drag so it cannot look stuck at the old
    // edge while the HWND is being moved through the desktop.
    indicator_.Hide();
    pinControl_.Hide();
}

}  // namespace ledge::native

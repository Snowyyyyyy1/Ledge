// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for Tick, focus return, foreground/destroy events and final state teardown
// [POS]: the per-tick driver; it calls into Motion, Geometry and Minimize when their deadlines arrive
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

void WindowController::Tick() {
    // Keep the independent surfaces moving while the target HWND is in a
    // geometry transition. Otherwise a pin fade can stall until the window
    // animation has finished.
    pinControl_.Tick();
    indicator_.Tick();
    // Repair identity before any rollback path interprets a missing HWND
    // property as a changed owner. The window may already be off-screen, so a
    // transient read/write failure must not discard its only recovery handle.
    if (IsStowed() && !HasValidTarget()) {
        // Tick runs every 8-250 ms. Each repair attempt opens the target
        // process and rewrites HWND properties, so a lasting failure is
        // retried with backoff and logged once per episode instead of on
        // every tick.
        const ULONGLONG now = GetTickCount64();
        if (identityRepairRetryAt_ != 0 && now < identityRepairRetryAt_) return;
        bool identityConflict = false;
        if (!RepairTargetIdentityIfSafe(identityConflict)) {
            // Never make a still-live off-screen target unreachable merely
            // because a transient HWND property read/write failed. Keep the
            // durable rescue and visible recovery surface; a conflicting or
            // replaced HWND remains fail-closed and is never manipulated.
            if (!identityConflict && target_ && IsWindow(target_)) {
                indicatorRecoveryPending_ = true;
                indicatorRetryAt_ = now + kIndicatorRetryDelayMs;
                identityRepairRetryAt_ = now + IdentityRepairRetryDelay(identityRepairAttempts_++);
                if (identityRepairAttempts_ == 1) {
                    Log(L"Managed target %p identity is temporarily unavailable; retaining takeover",
                        target_);
                }
                return;
            }
            identityRepairRetryAt_ = 0;
            identityRepairAttempts_ = 0;
            ClearStowedState();
            return;
        }
    }
    if (identityRepairAttempts_ != 0) {
        if (IsStowed()) {
            Log(L"Managed target %p identity recovered after %d repair attempts",
                target_, identityRepairAttempts_);
        }
        identityRepairRetryAt_ = 0;
        identityRepairAttempts_ = 0;
    }
    if ((rescueRollbackPending_ || rescueRollbackRemovalPending_) &&
        !RetryPendingRescueRollback()) {
        if (!rescueRollbackPending_ && !rescueRollbackRemovalPending_) {
            // The target identity changed while a transition rollback was
            // pending. Preserve the durable current rescue record, but do not
            // continue applying state to the reused HWND.
            ClearStowedState();
        }
        return;
    }
    if (!IsStowed()) {
        if (rescueCleanupPending_) RetryPendingCleanup();
        return;
    }

    // Reconcile a pending minimized-window rescue before branching on the
    // current visibility. The target can restore itself between ticks; in
    // that case the helper clears the stale retry so it cannot leak into a
    // later minimize cycle.
    RetryMinimizedPlacementIfNeeded();
    if (!IsStowed() || !target_ || !HasValidTarget()) return;

    if (IsIconic(target_)) {
        focusReturnPending_ = false;
        focusReturnRetryAt_ = 0;
        focusReturnRetryCount_ = 0;
        if (!IsStowed() || !target_ || !IsIconic(target_)) return;
        if (geometryRestoreRetryAt_ != 0) {
            // A failed takeover/restore must keep its last reachable handle even
            // when Windows minimized the target during the failure. The normal
            // minimize path still hides the indicator because it has no recovery
            // state to expose.
            if (indicatorRecoveryPending_) RetryIndicatorIfNeeded();
            return;
        }
        if (minimizedPlacementRetryPending_) return;
        HandleMinimizedTarget();
        return;
    }

    // Observe maximize before animation writes or a pending focus handoff.
    // A display event may not have arrived yet; an active user drag still
    // owns its final placement through the move/size reconciliation path.
    if (!userMoveInProgress_) {
        if (maximizedSuspended_) {
            if (TargetOwnsMonitor()) return;
            if (!ResumeMaximizedTarget()) return;
        } else if (TargetOwnsMonitor()) {
            SuspendMaximizedTarget();
            return;
        }
    }

    RetryFocusReturnIfNeeded();

    RestoreIndicatorAfterMinimize();
    if (indicatorHiddenForMinimize_) {
        // Placement/indicator reconciliation has not completed yet. Do not
        // let the normal hover watcher or a new DPI rehome act on a stale
        // Windows normal-placement frame.
        return;
    }

    RetryMinimizedExpand();

    if (animation_.has_value()) {
        TickAnimation();
        return;
    }

    if (userMoveInProgress_) {
        // WinEvent hooks are asynchronous and a remote desktop/session switch
        // can lose MOVESIZEEND. Without a recovery path the indicator remains
        // hidden forever after the user releases a dragged managed window.
        const ULONGLONG started = userMoveStartedAt_;
        const bool pointerReleased = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) == 0;
        if (userMoveIsMouseDrag_ && started != 0 &&
            GetTickCount64() - started >= kUserMoveWatchdogMs &&
            pointerReleased) {
            // The pointer is released and the end event was lost. Reconcile
            // the actual final frame now so a drag back into the desktop also
            // releases the session and removes the old indicator.
            Log(L"Move/size end was not observed for %p; reconciling final frame",
                target_);
            // The watchdog can recover a lost move-size-end event, but it
            // cannot prove that the user saw a preview. Reconcile the frame
            // without silently creating a new edge attachment.
            StowIfNearEdge(target_, 0, 0, false);
        }
        return;
    }
    const ULONGLONG tickNow = GetTickCount64();
    if (geometryRestoreRetryAt_ != 0) {
        // A failed rescue owns geometry now, not DPI/stow or affordance retry.
        AuditStowedGeometry();
        // Geometry recovery deliberately keeps the edge handle visible. If a
        // previous indicator was destroyed, retry it even while the target
        // remains in the bounded restore state.
        if (indicatorRecoveryPending_) RetryIndicatorIfNeeded();
        return;
    }
    const bool geometrySettling = tickNow < geometrySettlingUntil_;
    const bool settlingJustEnded = !geometrySettling && geometrySettlingUntil_ != 0;
    if (geometrySettling) {
        // Display/DPI/resume notifications can arrive as a burst. Defer only
        // placement retries while the OS is publishing intermediate monitor
        // geometry. Hover, indicator recovery, animation, and collapse logic
        // must continue to run during this window.
        if (repositionRecoveryPending_) {
            repositionRetryAt_ = std::max(repositionRetryAt_,
                                          geometrySettlingUntil_);
        }
        if (dpiRetryAt_ != 0) {
            dpiRetryAt_ = std::max(dpiRetryAt_, geometrySettlingUntil_);
        }
    } else if (settlingJustEnded) {
        // The first tick after settling is a barrier: audit the actual frame
        // before any retry/DPI path is allowed to call RepositionStowed().
        geometrySettlingUntil_ = 0;
        stowedGeometryAuditAt_ = 0;
    }

    if (!IsExpandedPlacement() && (settlingJustEnded || tickNow >= stowedGeometryAuditAt_)) {
        stowedGeometryAuditAt_ = tickNow + kStowedGeometryAuditIntervalMs;
        if (!AuditStowedGeometry()) return;
        // A successful release clears the target and stowed state. Do not
        // continue this tick into retry/DPI/hover logic with a released HWND.
        if (!IsStowed() || !target_) return;
    }

    if (!geometrySettling && repositionRecoveryPending_ && tickNow >= repositionRetryAt_) {
        // A display-change notification can arrive while Explorer is still
        // rebuilding monitor topology. Retry from the same UI timer instead
        // of leaving the target and its indicator at a dead display forever.
        repositionRecoveryPending_ = false;
        repositionRetryAt_ = 0;
        if (!RepositionStowed()) return;
    }
    RetryIndicatorIfNeeded();
    const double now = NowSeconds();
    const UINT currentDpi = GetDpiForWindow(target_);
    if (!geometrySettling && currentDpi != 0 && currentDpi != targetDpi_ &&
        tickNow >= dpiRetryAt_) {
        if (RepositionStowed()) {
            targetDpi_ = currentDpi;
            dpiRetryAt_ = 0;
        } else {
            dpiRetryAt_ = tickNow + 250;
        }
    }
    if (!IsExpandedPlacement()) {
        if (!hoverPending_) return;
        if ((GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0) {
            hoverPending_ = false;
            hoverStartedAt_ = 0;
            return;
        }
        if (IsHoverSuppressed()) {
            hoverPending_ = false;
            hoverStartedAt_ = 0;
            return;
        }
        if (now - hoverStartedAt_ >=
            static_cast<double>(std::max(0, config_.hoverDelayMs)) / 1000.0) {
            Expand(false);
        }
        return;
    }

    // Expanded windows can be moved or resized by their owner without a DPI
    // change. Always refresh geometry before deriving the hover-safe rect and
    // pin position; stale expandedRect_ leaves controls floating at the old
    // location.
    RECT actualExpanded{};
    if (!GetWindowRectChecked(target_, actualExpanded)) return;
    expandedRect_ = actualExpanded;

    POINT cursor{};
    if (!GetCursorPos(&cursor)) return;
    RECT safe = expandedRect_;
    const UINT hoverDpi = currentDpi != 0
        ? currentDpi
        : (targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_);
    InflateRect(&safe,
                LogicalPointsToPixels(config_.hoverToleranceX, hoverDpi),
                LogicalPointsToPixels(config_.hoverToleranceY, hoverDpi));
    const bool overIndicator = indicator_.IsPointInVisibleRegion(cursor);
    if (IsExpandedPlacement()) {
        HMONITOR monitor = MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (monitor && GetMonitorInfoW(monitor, &info)) {
            const UINT dpi = hoverDpi;
            const COLORREF accent = indicator_.accentColor();
            // The safe rect lies inside the trigger, so the trigger alone
            // decides when the tab extends.
            const bool extendPin = pinned_ ||
                (pinControl_.hasLayout() &&
                 PtInRect(&pinControl_.triggerRect(), cursor) != FALSE);
            pinControl_.Update(VisibleFrame(target_, expandedRect_), info.rcWork,
                               edge_ == ledge::core::Edge::right, extendPin, pinned_, accent, dpi,
                               config_.pinnedWindowOutline);
        }
    }
    const bool overPin = pinControl_.hasLayout() &&
                         PtInRect(&pinControl_.safeRect(), cursor) != FALSE;
    const bool mouseInside = PtInRect(&safe, cursor) != FALSE || overIndicator || overPin;
    const bool mouseDown = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
    // A target-owned menu is still logical target activity. This is only the
    // watcher sample; the popup never becomes a coordinator/session target.
    const HWND foreground = GetForegroundWindow();
    const auto appActivity = SampleAppActivity(foreground, cursor, mouseInside, tickNow);
    if (expandedWatch_.step(now, mouseInside, mouseDown, appActivity) ==
        ledge::core::ExpandedWatchDecision::collapse) {
        Collapse();
    }
}

bool WindowController::ReturnFocus() {
    const HWND foreground = GetForegroundWindow();
    if (foreground != target_ &&
        IsUsableTarget(foreground, ownMessageWindow_, indicator_.hwnd())) {
        // The user has already moved to a valid foreground window. This is
        // the macOS contract: do not interrupt a later user decision merely
        // because the managed window finished collapsing asynchronously.
        focusReturnPending_ = false;
        focusReturnRetryAt_ = 0;
        focusReturnRetryCount_ = 0;
        focusReturnWindow_ = foreground;
        return true;
    }

    if (!focusReturnPending_) {
        // Match the macOS coordinator's one-beat delay. This gives a user
        // expanding the indicator immediately after collapse priority over
        // an automatic focus decision, without sleeping on the UI thread.
        ScheduleFocusReturnRetry();
        return false;
    }

    // The window that was foreground before this session was stowed is the
    // strongest focus-history signal. Keep it ahead of a new z-order scan;
    // otherwise another visible window can move above it while the managed
    // window is collapsed and receive the user's keyboard input instead.
    std::vector<HWND> candidates;
    if (focusReturnWindow_ != target_ &&
        IsUsableTarget(focusReturnWindow_, ownMessageWindow_, indicator_.hwnd())) {
        candidates.push_back(focusReturnWindow_);
    }

    // EnumWindows returns z-order, but the macOS behavior is app-first: a
    // visible sibling of the app being stowed should receive keyboard focus
    // before an unrelated application. FindFocusCandidates applies that
    // ordering using targetProcessId_. Append only candidates not already
    // represented by the saved pre-stow window.
    const auto freshCandidates = FindFocusCandidates(
        target_, ownMessageWindow_, indicator_.hwnd(), targetProcessId_);
    for (const HWND candidate : freshCandidates) {
        if (std::find(candidates.begin(), candidates.end(), candidate) == candidates.end()) {
            candidates.push_back(candidate);
        }
    }
    for (const HWND candidate : candidates) {
        // SetForegroundWindow can succeed before the foreground event is
        // delivered to this process. Do not use the synchronous checked
        // helper here: treating that short observation window as a denial
        // makes the same pass activate several candidates in succession and
        // can leave keyboard input on the wrong application.
        if (!HandOffForeground(candidate, nullptr)) {
            Log(L"Focus return handoff was not available for %p; trying next candidate",
                candidate);
            continue;
        }

        focusReturnWindow_ = candidate;
        if (GetForegroundWindow() == candidate) {
            focusReturnPending_ = false;
            focusReturnRetryAt_ = 0;
            focusReturnRetryCount_ = 0;
            return true;
        }

        // The request was accepted, but the foreground event is still in
        // flight. Keep this candidate at the head of the next attempt and
        // wait for the normal UI tick to verify it instead of trying another
        // process now.
        Log(L"Focus return accepted for %p; waiting for foreground confirmation",
            candidate);
        ScheduleFocusReturnRetry();
        return false;
    }

    // Foreground activation can be denied by Windows' foreground-lock rules,
    // and a sibling can become visible just after this pass. Retry from the
    // existing UI timer instead of blocking this thread or sleeping here.
    ScheduleFocusReturnRetry();
    return false;
}

void WindowController::HandleForeground(HWND window, bool revealAuthorized) {
    window = TopLevelWindow(window);
    if (!IsStowed() || window != target_) return;
    // Windows can deliver the foreground event for an iconic window before
    // the next controller tick observes the minimize. Reconcile immediately;
    // otherwise Expand(true) restores Windows' stale normal-placement frame
    // and the HWND can visibly jump away from its edge entry.
    if (IsIconic(target_)) {
        HandleMinimizedTarget();
        if (revealAuthorized) RequestRevealAfterMinimize();
        return;
    }
    // Foreground arrival alone is not a reveal request. Explorer can choose
    // this HWND as a fallback when an unrelated taskbar window is minimized.
    if (!revealAuthorized || IsExpandedPlacement() || userMoveInProgress_ || indicatorHiddenForMinimize_ ||
        maximizedSuspended_ || minimizedRevealQueued_) {
        return;
    }
    Expand(true);
}

void WindowController::HandleDestroyed(HWND target, ULONG_PTR sessionToken) {
    if (target != target_) return;
    if (sessionToken == 0 || sessionToken != sessionToken_) {
        Log(L"Ignoring destroy event for stale session on HWND %p", target);
        return;
    }
    DWORD processId = 0;
    if (GetWindowThreadProcessId(target, &processId) != 0 && processId != targetProcessId_) {
        Log(L"Ignoring destroy event for reused HWND %p", target);
        return;
    }
    if (processId != 0 && (GetPropW(target, kStowedProperty) != Marker() ||
                           GetPropW(target, kStowedTokenProperty) != TokenMarker(sessionToken_))) {
        Log(L"Ignoring destroy event for an unmarked reused HWND %p", target);
        return;
    }
    if (IsProcessAlive(targetProcessId_)) {
        const bool rescueRemoved = RemoveCurrentRescue();
        if (!rescueRemoved) rescueCleanupPending_ = true;
        ClearStowedState(rescueRemoved);
    } else {
        Log(L"Preserving rescue record after process exit for %p", target);
        ClearStowedState();
    }
    Log(L"Cleared destroyed target %p", target);
}

void WindowController::ClearStowedState(bool forgetRescueRecord) {
    CancelAnimation();
    geometryRestoreRetryAt_ = 0;
    bool propertiesCleared = true;
    bool preserveCleanupSession = rescueCleanupPending_ && target_ && IsWindow(target_);
    const bool preserveRecoveryIdentity = !forgetRescueRecord && rescueRecord_.has_value();
    if (!preserveRecoveryIdentity && !preserveCleanupSession && target_ &&
        GetPropW(target_, kStowedProperty) == Marker() &&
        GetPropW(target_, kStowedTokenProperty) == TokenMarker(sessionToken_)) {
        propertiesCleared = RemoveStowProperties(target_);
        if (!propertiesCleared) {
            // The logical session can still be released after a user drag,
            // but keep the failure visible. The next stow in this process will
            // retry removal before installing a new marker.
            Log(L"Could not verify removal of Ledge marker from %p", target_);
        }
    }
    if (!propertiesCleared) {
        rescueCleanupPending_ = true;
        preserveCleanupSession = target_ && IsWindow(target_);
    }
    indicator_.Hide();
    indicator_.SetPinned(false);
    pinControl_.SetPinned(false);
    pinControl_.Hide();

    // A release/restore can succeed visually while either the HWND marker or
    // rescue file cleanup is temporarily denied. Keep the controller and its
    // identity alive so the timer can retry; pruning this entry would strand a
    // marker on the user's window forever.
    if (preserveCleanupSession && !forgetRescueRecord) {
        placement_ = Placement::floating;
        stowedFromMaximize_ = false;
        hoverPending_ = false;
        hoverStartedAt_ = 0;
        indicatorHoverLocked_ = false;
        pinned_ = false;
        userMoveInProgress_ = false;
        authoredMoveRect_ = {};
        authoredMoveUntil_ = 0;
        userMoveStartedAt_ = 0;
        userMoveIsMouseDrag_ = false;
        userMoveStartRect_ = {};
        userMoveStartValid_ = false;
        indicatorRecoveryPending_ = false;
        indicatorRetryAt_ = 0;
        repositionRecoveryPending_ = false;
        repositionRetryAt_ = 0;
        repositionFocusReturnPending_ = false;
        repositionExpandRetryPending_ = false;
        repositionExpandRetryAfterReveal_ = false;
        indicatorHiddenForMinimize_ = false;
        maximizedSuspended_ = false;
        minimizedRevealQueued_ = false;
        minimizedRestoreRect_ = {};
        minimizedRestoreRectValid_ = false;
        minimizedAfterReveal_ = false;
        minimizedWasPinned_ = false;
        minimizedExpandRetryPending_ = false;
        minimizedExpandRetryAfterReveal_ = false;
        minimizedPlacementRetryPending_ = false;
        minimizedPlacementRetryDestination_ = {};
        minimizedPlacementRetryBasis_ = {};
        minimizedPlacementRetryCount_ = 0;
        minimizedPlacementRetryAt_ = 0;
        expandedWatch_.reset();
        transientForeground_ = nullptr;
        transientForegroundUntil_ = 0;
        rescueRollbackPending_.reset();
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        focusReturnWindow_ = nullptr;
        focusReturnPending_ = false;
        focusReturnRetryAt_ = 0;
        focusReturnRetryCount_ = 0;
        originalRect_ = {};
        stowedRect_ = {};
        expandedRect_ = {};
        stowedGeometryAuditAt_ = 0;
        geometrySettlingUntil_ = 0;
        geometryUnresolvedRounds_ = 0;
        geometryCorrectionFights_ = 0;
        geometryCorrectionPending_ = false;
        return;
    }

    target_ = nullptr;
    targetProcessId_ = 0;
    targetProcessCreationTime_ = 0;
    targetImagePath_.clear();
    sessionToken_ = 0;
    targetDpi_ = USER_DEFAULT_SCREEN_DPI;
    dpiRetryAt_ = 0;
    stowedGeometryAuditAt_ = 0;
    geometrySettlingUntil_ = 0;
    geometryUnresolvedRounds_ = 0;
    geometryCorrectionFights_ = 0;
    geometryCorrectionPending_ = false;
    placement_ = Placement::floating;
    stowedFromMaximize_ = false;
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    indicatorHoverLocked_ = false;
    pinned_ = false;
    userMoveInProgress_ = false;
    authoredMoveRect_ = {};
    authoredMoveUntil_ = 0;
    userMoveStartedAt_ = 0;
    userMoveIsMouseDrag_ = false;
    userMoveStartRect_ = {};
    userMoveStartValid_ = false;
    indicatorRecoveryPending_ = false;
    indicatorRetryAt_ = 0;
    repositionRecoveryPending_ = false;
    repositionRetryAt_ = 0;
    repositionFocusReturnPending_ = false;
    repositionExpandRetryPending_ = false;
    repositionExpandRetryAfterReveal_ = false;
    indicatorHiddenForMinimize_ = false;
    maximizedSuspended_ = false;
    minimizedRevealQueued_ = false;
    minimizedRestoreRect_ = {};
    minimizedRestoreRectValid_ = false;
    minimizedAfterReveal_ = false;
    minimizedWasPinned_ = false;
    minimizedExpandRetryPending_ = false;
    minimizedExpandRetryAfterReveal_ = false;
    minimizedPlacementRetryPending_ = false;
    minimizedPlacementRetryDestination_ = {};
    minimizedPlacementRetryBasis_ = {};
    minimizedPlacementRetryCount_ = 0;
    minimizedPlacementRetryAt_ = 0;
    expandedWatch_.reset();
    transientForeground_ = nullptr;
    transientForegroundUntil_ = 0;
    focusReturnWindow_ = nullptr;
    focusReturnPending_ = false;
    focusReturnRetryAt_ = 0;
    focusReturnRetryCount_ = 0;
    originalRect_ = {};
    stowedRect_ = {};
    expandedRect_ = {};
    rescueRollbackPending_.reset();
    rescueRollbackRemovalPending_ = false;
    rescueRollbackRemovalExpected_.reset();
    rescueRollbackRetryAt_ = 0;
    // A runtime session can end while its disk record remains the only recovery proof.
    if (forgetRescueRecord && propertiesCleared) {
        rescueRecord_.reset();
        rescueCleanupPending_ = false;
    }
}

}  // namespace ledge::native

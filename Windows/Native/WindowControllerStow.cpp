// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for stow entry points: hotkey/drop stow, near-edge stow, release, resize reconcile and re-stow
// [POS]: moves a floating target into Placement::stowed; Expand and Restore leave that placement
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

bool WindowController::Stow(HWND target, DWORD expectedProcessId,
                            ULONGLONG expectedProcessCreationTime) {
    return StowAtEdge(target, std::nullopt, expectedProcessId, expectedProcessCreationTime);
}

bool WindowController::StowIfNearEdge(HWND target, DWORD expectedProcessId,
                                      ULONGLONG expectedProcessCreationTime,
                                      bool allowAutomaticSnap) {
    target = TopLevelWindow(target);
    if (!target) return false;

    if (IsStowed()) {
        if (target != target_) return false;
        const RECT moveStart = userMoveStartRect_;
        const bool hadMoveStart = userMoveStartValid_;
        const auto finishUserMove = [this](bool result) {
            RestoreIndicatorAfterUserMove();
            return result;
        };
        userMoveInProgress_ = false;
        authoredMoveRect_ = {};
        authoredMoveUntil_ = 0;
        userMoveStartedAt_ = 0;
        userMoveIsMouseDrag_ = false;
        userMoveStartValid_ = false;
        if (!HasValidTarget()) {
            // MOVESIZESTART hides the edge affordance. If the HWND was closed
            // or reused before MOVESIZEEND, clear the session instead of
            // retaining a stowed entry with a permanently hidden indicator.
            ClearStowedState();
            return false;
        }
        if (IsIconic(target_)) {
            HandleMinimizedTarget();
            return false;
        }

        RECT frame{};
        if (!GetWindowRectChecked(target_, frame)) return finishUserMove(false);
        if (geometryRestoreRetryAt_ != 0) {
            // A user can rescue the window while automatic restore is pending.
            // Release only its verified final placement; do not re-stow it.
            return finishUserMove(ReleaseInPlace(frame));
        }
        HMONITOR monitor = MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (!monitor || !GetMonitorInfoW(monitor, &info)) return finishUserMove(false);

        const bool sizeChanged = hadMoveStart &&
            (frame.right - frame.left != moveStart.right - moveStart.left ||
             frame.bottom - frame.top != moveStart.bottom - moveStart.top);

        // A maximize reached through a drag (the top-edge gesture) presents
        // itself as a size change. It must be classified before the resize
        // branch: ReconcileUserResize() would otherwise adopt the monitor-sized
        // frame as the managed geometry, persist it into the rescue record, and
        // leave the session expanded over a maximized window. A maximize is a
        // suspension, not a resize.
        if (IsZoomed(target_) || IsFullscreenFrame(frame, info.rcMonitor)) {
            SuspendMaximizedTarget();
            return finishUserMove(true);
        }

        const bool originUnchanged = hadMoveStart &&
            CloseEnough(frame.left, moveStart.left, kResizeOriginTolerance) &&
            CloseEnough(frame.top, moveStart.top, kResizeOriginTolerance);
        const bool resizeAnchorStable = hadMoveStart && HasStableResizeAnchor(moveStart, frame);
        const bool resizeStayedOnManagedEdge =
            IsNearManagedEdge(frame, info.rcWork, edge_);
        const bool resize = sizeChanged &&
            (IsExpandedPlacement() || originUnchanged || resizeAnchorStable || resizeStayedOnManagedEdge);
        if (resize) {
            // EVENT_SYSTEM_MOVESIZESTART is also emitted for a border resize.
            // Keep a genuine border resize in the managed state even when the
            // left or top border moved. An expanded window may be resized in
            // place; a collapsed one must still remain on its managed edge.
            return finishUserMove(ReconcileUserResize(frame, info.rcMonitor, info.rcWork));
        }

        // EVENT_SYSTEM_MOVESIZESTART also fires for a click that does not
        // produce a meaningful geometry change. Treat a sub-5px movement as a
        // no-op so it cannot accidentally trigger release/re-stow logic.
        if (hadMoveStart) {
            const long long deltaX = static_cast<long long>(frame.left) - moveStart.left;
            const long long deltaY = static_cast<long long>(frame.top) - moveStart.top;
            if (std::abs(deltaX) < kMinimumDragDistance &&
                std::abs(deltaY) < kMinimumDragDistance) {
                Log(L"Ignoring sub-threshold managed drag for %p", target_);
                return finishUserMove(true);
            }
        }

        // A managed window can receive a move-size end event without a
        // visible preview (keyboard move, programmatic reposition, or an
        // event race). Preserve the macOS admission rule: only a drag that
        // displayed the edge affordance may automatically re-stow.
        if (!allowAutomaticSnap) {
            return finishUserMove(ReleaseInPlace(frame));
        }

        RECT finalFrame{};
        const auto edge = SnapEdgeForWindow(
            target_, ownMessageWindow_, indicator_.hwnd(), &finalFrame, nullptr);
        if (!edge.has_value()) return finishUserMove(ReleaseInPlace(frame));
        return finishUserMove(ReStowAfterUserMove(target_, *edge));
    }

    const auto edge = SnapEdgeForWindow(target, ownMessageWindow_, indicator_.hwnd());
    if (!edge.has_value()) return false;
    return StowAtEdge(target, edge, expectedProcessId, expectedProcessCreationTime);
}

bool WindowController::ReleaseInPlace(const RECT& current) {
    // A drag away is already the user's explicit placement choice. Never move
    // it back to originalRect_; only release after verifying that the current
    // visible frame is reachable, otherwise keep the rescue record and entry.
    RECT actual{};
    if (!HasValidTarget() || !IsWindowVisible(target_) || IsIconic(target_) ||
        !GetWindowRectChecked(target_, actual) || !MatchesRect(actual, current) ||
        !IsReachableOnAnyMonitor(actual)) {
        Log(L"Managed target %p was moved to an unreachable frame; retaining rescue state", target_);
        return false;
    }
    if (rescueRollbackPending_ || rescueRollbackRemovalPending_) {
        const bool rollbackSettled = RetryPendingRescueRollback();
        if (!rollbackSettled || rescueRollbackPending_ || rescueRollbackRemovalPending_) {
            if (rescueRollbackPending_ || rescueRollbackRemovalPending_) {
                Log(L"Release of %p waits for rescue rollback persistence", target_);
            } else {
                Log(L"Release of %p cancelled because rescue rollback identity changed", target_);
                ClearStowedState();
            }
            return false;
        }
    }
    CancelAnimation();
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    // The target is being released from Ledge ownership. Hide the affordance
    // before any cleanup call can fail; a stale rail must never suggest that
    // the window is still managed after the user dragged it back on-screen.
    indicator_.Hide();
    indicatorRecoveryPending_ = false;
    indicatorRetryAt_ = 0;
    pinControl_.Hide();
    const HANDLE ownerStart = target_ ? GetPropW(target_, kStowedOwnerStartProperty) : nullptr;

    // Remove the HWND identity first. The rescue record is the durable
    // counterpart of that identity, so if either half of the cleanup fails,
    // restore/retain both instead of leaving a record or marker orphaned.
    if (!RemoveStowProperties(target_)) {
        rescueCleanupPending_ = true;
        RestoreStowProperties(target_, Marker(), GetCurrentProcessId(), sessionToken_, ownerStart);
        const HWND released = target_;
        ClearStowedState(false);
        Log(L"Released managed target %p visually; marker cleanup remains pending", released);
        return false;
    }
    if (!RemoveCurrentRescue()) {
        rescueCleanupPending_ = true;
        if (!RestoreStowProperties(target_, Marker(), GetCurrentProcessId(), sessionToken_, ownerStart)) {
            Log(L"Could not restore managed identity after rescue cleanup failure for %p", target_);
        }
        const HWND released = target_;
        ClearStowedState(false);
        Log(L"Released managed target %p visually; rescue cleanup remains pending", released);
        return false;
    }
    const HWND released = target_;
    ClearStowedState(true);
    Log(L"Released managed target %p at the verified reachable frame", released);
    return true;
}

bool WindowController::ReleaseAfterGeometryFailure(const RECT& current) {
    Log(L"Managed target %p exceeded the geometry audit budget at frame (%ld,%ld)-(%ld,%ld); "
        L"attempting safe restore before release", target_, current.left, current.top,
        current.right, current.bottom);

    // Prefer the same reachable restore path used by an explicit indicator
    // click. This keeps a transient SetWindowPos failure from stranding a
    // window at a nearly invisible edge frame.
    if (Restore(false)) return true;
    if (!IsStowed()) return false;

    // A target can reject our exact destination yet choose a reachable frame.
    // Re-read after Restore: the audit's input predates the attempted move.
    RECT actual{};
    if (HasValidTarget() && IsWindowVisible(target_) && !IsIconic(target_) &&
        GetWindowRectChecked(target_, actual) && IsReachableOnAnyMonitor(actual)) {
        return ReleaseInPlace(actual);
    }

    // Exhausting the correction budget is not evidence of rescue. Keep both
    // the live session and durable identity, but leave a visible edge handle
    // so the user can explicitly retry Restore() instead of losing the window.
    CancelAnimation();
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    ClearExpandedPlacement();
    expandedRect_ = {};
    pinned_ = false;
    expandedWatch_.reset();
    indicator_.SetPinned(false);
    EnterGeometryRecovery(RECT{},
                           targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_);
    Log(L"Managed target %p rescue remains unverified; retained live session, rescue record, "
        L"and recovery indicator", target_);
    return false;
}

bool WindowController::ReconcileUserResize(const RECT& current, const RECT& display,
                                           const RECT& workArea) {
    if (!IsValidRect(current)) return false;

    // A resize notification can also be emitted after the user has pulled a
    // collapsed window fully back into the desktop. The final reachable frame
    // is then an explicit release, not a new collapsed geometry to persist.
    // Decide this before changing originalRect_ or the rescue payload.
    if (!IsExpandedPlacement() && !IsNearManagedEdge(current, workArea, edge_) &&
        IsReachableOnAnyMonitor(current)) {
        return ReleaseInPlace(current);
    }

    const RECT previousOriginal = originalRect_;
    const RECT previousStowed = stowedRect_;
    const auto previousRescue = rescueRecord_;
    const int width = current.right - current.left;
    const int height = current.bottom - current.top;
    // Keep the user's original restore location, but remember the new size so
    // a later expand/collapse/restore does not silently undo a resize.
    originalRect_.right = originalRect_.left + width;
    originalRect_.bottom = originalRect_.top + height;

    const UINT windowDpi = GetDpiForWindow(target_);
    const UINT dpi = windowDpi == 0
        ? (targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_) : windowDpi;
    const ledge::core::ScreenBox screen{ToCoreRect(display), ToCoreRect(workArea)};
    const ledge::core::Point origin = ledge::core::collapsedOrigin(
        edge_, ToCoreRect(current), screen);
    RECT indicatorFrame{};
    if (!BuildRect(origin, width, height, indicatorFrame)) {
        originalRect_ = previousOriginal;
        Log(L"Computed stowed resize RECT is outside Win32 bounds for %p", target_);
        return false;
    }
    if (!PersistCurrentRescue(indicatorFrame, display, workArea, dpi)) {
        originalRect_ = previousOriginal;
        Log(L"Resize rescue update failed for %p; keeping the previous recovery payload", target_);
        return false;
    }

    if (!IsExpandedPlacement()) {
        // The visible part of a collapsed HWND is not its authoritative
        // stowed frame. Recompute the off-screen origin from the new size and
        // make the physical window agree before committing the cache.
        if (!MoveTarget(indicatorFrame, L"collapsed resize")) {
            originalRect_ = previousOriginal;
            stowedRect_ = previousStowed;
            if (!RestorePreviousRescue(previousRescue)) {
                Log(L"Could not restore the previous resize rescue payload for %p; "
                    L"rollback retry scheduled", target_);
            }
            Log(L"Collapsed resize could not reach its authoritative edge frame for %p", target_);
            return false;
        }
        stowedRect_ = indicatorFrame;
    } else {
        expandedRect_ = current;
        stowedRect_ = indicatorFrame;
    }
    if (!ShowIndicator(indicatorFrame, workArea, dpi)) {
        Log(L"Indicator refresh after resize failed for %p; retry scheduled", target_);
    }
    if (windowDpi != 0) targetDpi_ = windowDpi;
    dpiRetryAt_ = 0;
    return true;
}

bool WindowController::ReStowAfterUserMove(HWND target, ledge::core::Edge edge) {
    if (!IsStowed() || target != target_ || !HasValidTarget()) return false;

    RECT userFrame{};
    if (!GetWindowRectChecked(target_, userFrame) || !IsReachableOnAnyMonitor(userFrame)) {
        // Do not trade a known recovery record for a new edge position that
        // the user may not be able to reach if the second transaction fails.
        Log(L"Managed target %p is not safely reachable for re-stow; retaining rescue state",
            target_);
        return false;
    }

    // Reuse the normal stow transaction so the new user-selected frame becomes
    // the restore frame and receives a fresh, self-consistent rescue record.
    // We must first remove the old record; if that fails, retain the old owner
    // and marker rather than silently losing recovery for an off-screen window.
    CancelAnimation();
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    if (!RemoveCurrentRescue()) {
        rescueCleanupPending_ = true;
        Log(L"Could not re-stow managed target %p because rescue cleanup is pending", target_);
        return false;
    }
    ClearStowedState(true);
    if (StowAtEdge(target, edge)) return true;

    // StowAtEdge either rolled back to the user's reachable frame and left the
    // controller floating, or retained a rescue state because the rollback was
    // denied. If it retained a state but the HWND is nevertheless reachable,
    // release it explicitly instead of leaving a stale edge entry behind.
    if (IsStowed()) {
        RECT actual{};
        if (GetWindowRectChecked(target_, actual) && IsReachableOnAnyMonitor(actual)) {
            ReleaseInPlace(actual);
        }
    }
    return false;
}

bool WindowController::StowAtEdge(HWND target, std::optional<ledge::core::Edge> requestedEdge,
                                  DWORD expectedProcessId,
                                  ULONGLONG expectedProcessCreationTime) {
    target = TopLevelWindow(target);
    if (IsStowed()) return target_ == target ? Restore() : false;
    if (rescueCleanupPending_ && !RetryPendingCleanup()) {
        Log(L"Previous rescue cleanup is still pending; stow cancelled for %p", target);
        return false;
    }
    if (rescueStore_.load(UnixNow()).has_value()) {
        ReplayPending();
        if (rescueStore_.load(UnixNow()).has_value() && !DiscardUnreplayableRescue()) {
            Log(L"An exact rescue match is still pending; stow cancelled for %p", target);
            return false;
        }
    }
    if (!IsUsableTarget(target, ownMessageWindow_, indicator_.hwnd())) {
        Log(L"Rejected stow target %p", target);
        return false;
    }

    // A maximized HWND cannot be moved by SetWindowPos, so stowing its frame
    // only moved the restore rectangle: Ledge logged "Stowed geometry
    // succeeded" (and wrote a rescue record) while the user still saw the
    // window filling the screen. Leave the maximize state first, remember it,
    // and put it back on reveal. Verified on Windows 11 (2026-09-10) by
    // maximizing the foreground window and pressing the stow hotkey.
    const bool stowFromMaximize = IsZoomed(target) != FALSE;
    if (stowFromMaximize && !LeaveMaximizeStateFor(target)) {
        Log(L"Could not leave the maximize state before stowing %p", target);
        return false;
    }
    const auto restoreMaximizedPreflight = [this, target, stowFromMaximize] {
        if (!stowFromMaximize || !IsWindow(target) || IsIconic(target) || IsZoomed(target)) {
            return true;
        }
        ShowWindow(target, SW_MAXIMIZE);
        const bool restored = IsZoomed(target) != FALSE;
        if (!restored) {
            Log(L"Could not restore the maximize state after preflight failure for %p", target);
        }
        return restored;
    };

    RECT original{};
    if (!GetWindowRectChecked(target, original)) {
        restoreMaximizedPreflight();
        return false;
    }
    // Only an edge drop passes an edge, and only a drop was just snapped by
    // Windows; a hotkey stow of a window the user snapped keeps its half.
    if (requestedEdge.has_value()) {
        if (const auto preSnap = PreSnapFrame(target)) {
            Log(L"Stowing %p from its pre-snap frame", target);
            original = *preSnap;
        }
    }
    const HWND previousForeground = GetForegroundWindow();

    DWORD processId = 0;
    if (GetWindowThreadProcessId(target, &processId) == 0 || processId == 0) {
        Log(L"GetWindowThreadProcessId failed for %p", target);
        restoreMaximizedPreflight();
        return false;
    }
    const auto processCreationTime = ProcessStartTime(processId);
    const auto imagePath = ProcessImagePath(processId);
    if (!processCreationTime.has_value() || !imagePath.has_value()) {
        Log(L"Could not establish rescue identity for %p; stow cancelled", target);
        restoreMaximizedPreflight();
        return false;
    }
    if ((expectedProcessId != 0 || expectedProcessCreationTime != 0) &&
        (expectedProcessId == 0 || expectedProcessCreationTime == 0 ||
         processId != expectedProcessId || *processCreationTime != expectedProcessCreationTime)) {
        Log(L"Rejected stow for HWND %p because its process identity changed after admission", target);
        restoreMaximizedPreflight();
        return false;
    }
    HMONITOR monitor = MonitorFromWindow(target, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) {
        Log(L"GetMonitorInfoW failed for %p: %lu", target, GetLastError());
        restoreMaximizedPreflight();
        return false;
    }

    const int width = original.right - original.left;
    const int height = original.bottom - original.top;
    const ledge::core::Rect frame = ToCoreRect(original);
    const ledge::core::ScreenBox screen{ToCoreRect(info.rcMonitor), ToCoreRect(info.rcWork)};
    // A drop edge already passed SnapEdgeForWindow's seam check. The hotkey
    // picks the nearer half, which can be the edge shared with an extended
    // display; collapsing past it would park the window on that display.
    const auto edge = requestedEdge.has_value()
        ? requestedEdge
        : ledge::core::stowEdge(
              frame, screen.visible,
              IsSharedWorkAreaSeam(monitor, info.rcMonitor, ledge::core::Edge::left),
              IsSharedWorkAreaSeam(monitor, info.rcMonitor, ledge::core::Edge::right));
    if (!edge.has_value()) {
        Log(L"Both edges of the monitor holding %p border another display; stow cancelled",
            target);
        restoreMaximizedPreflight();
        return false;
    }
    edge_ = *edge;
    const ledge::core::Point origin = ledge::core::collapsedOrigin(edge_, frame, screen);
    RECT stowed{};
    if (!BuildRect(origin, width, height, stowed)) {
        Log(L"Computed stow RECT is outside Win32 bounds for %p", target);
        restoreMaximizedPreflight();
        return false;
    }
    const ULONG_PTR sessionToken = NextSessionToken();
    const UINT queriedDpi = GetDpiForWindow(target);
    const UINT targetDpi = queriedDpi == 0 ? USER_DEFAULT_SCREEN_DPI : queriedDpi;
    std::optional<ledge::core::RescueRecord> pendingRecord;
    const auto discardPendingRecord = [&] {
        if (!pendingRecord.has_value()) return true;
        if (!rescueStore_.remove(*pendingRecord)) {
            Log(L"Rescue record cleanup failed while rolling back %p", target);
            return false;
        }
        pendingRecord.reset();
        return true;
    };
    const auto rollbackIdentityInstallation = [&] {
        const HANDLE ownerStart = GetPropW(target, kStowedOwnerStartProperty);
        if (RemoveStowProperties(target) && discardPendingRecord()) {
            restoreMaximizedPreflight();
            return;
        }

        // A partially installed marker is the identity proof for the pending
        // rescue. Never delete that durable record while the HWND cleanup is
        // uncertain; restore the complete marker so the next startup can
        // still identify and replay it.
        if (!RestoreStowProperties(target, Marker(), GetCurrentProcessId(), sessionToken, ownerStart)) {
            Log(L"Could not restore partial stow identity for %p", target);
        }
        restoreMaximizedPreflight();
    };
    const auto initializeManagedState = [&] {
        target_ = target;
        targetProcessId_ = processId;
        targetProcessCreationTime_ = *processCreationTime;
        targetImagePath_ = *imagePath;
        sessionToken_ = sessionToken;
        targetDpi_ = targetDpi;
        dpiRetryAt_ = 0;
        originalRect_ = original;
        stowedRect_ = stowed;
        stowedFromMaximize_ = stowFromMaximize;
        expandedRect_ = {};
        placement_ = Placement::stowed;
        hoverPending_ = false;
        hoverStartedAt_ = 0;
        indicatorHoverLocked_ = false;
        pinned_ = false;
        expandedWatch_.reset();
        transientForeground_ = nullptr;
        transientForegroundUntil_ = 0;
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        pinControl_.Hide();
        rescueCleanupPending_ = false;
        userMoveInProgress_ = false;
        authoredMoveRect_ = {};
        authoredMoveUntil_ = 0;
        userMoveStartedAt_ = 0;
        userMoveIsMouseDrag_ = false;
        userMoveStartRect_ = {};
        userMoveStartValid_ = false;
        indicatorRecoveryPending_ = false;
        indicatorRetryAt_ = 0;
        indicatorHiddenForMinimize_ = false;
        maximizedSuspended_ = false;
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
        rescueRecord_ = *pendingRecord;
        rescueRollbackPending_.reset();
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        if (previousForeground != target &&
            IsUsableTarget(previousForeground, ownMessageWindow_, indicator_.hwnd())) {
            focusReturnWindow_ = previousForeground;
        } else {
            const auto candidates = FindFocusCandidates(
                target, ownMessageWindow_, indicator_.hwnd(), targetProcessId_);
            focusReturnWindow_ = candidates.empty() ? nullptr : candidates.front();
        }
        indicator_.SetAppIdentity(*imagePath);
        indicator_.RefreshHoverState();
    };
    const auto retainRecoveryState = [&] {
        initializeManagedState();
    };

    const HANDLE existingMarker = GetPropW(target, kStowedProperty);
    if (existingMarker != nullptr) {
        const HANDLE existingOwnerMarker = GetPropW(target, kStowedOwnerProperty);
        const HANDLE existingOwnerStartMarker = GetPropW(target, kStowedOwnerStartProperty);
        const DWORD ownerProcessId = existingOwnerMarker
            ? static_cast<DWORD>(reinterpret_cast<ULONG_PTR>(existingOwnerMarker)) : 0;
        bool ownerIsLive = false;
        if (ownerProcessId != 0) {
            const auto currentStart = ProcessStartTime(ownerProcessId);
            if (currentStart.has_value() && existingOwnerStartMarker != nullptr) {
                ownerIsLive = OwnerStartMarker(*currentStart) == existingOwnerStartMarker;
            } else {
                ownerIsLive = IsProcessAlive(ownerProcessId);
            }
        }
        if (existingMarker == Marker()) {
            // The current process may have cleared its in-memory session after
            // a best-effort property cleanup failed. Remove that own stale
            // marker before accepting a fresh stow; another live process uses
            // a different per-process marker and remains protected below.
            if (!RemoveStowProperties(target)) {
                Log(L"Could not clear this process's stale Ledge marker: %p", target);
                restoreMaximizedPreflight();
                return false;
            }
        } else if (ownerIsLive) {
            Log(L"Window already has a live Ledge stow marker: %p", target);
            restoreMaximizedPreflight();
            return false;
        } else if (!RemoveStowProperties(target)) {
            Log(L"Could not clear a dead Ledge marker: %p", target);
            restoreMaximizedPreflight();
            return false;
        }
    }
    pendingRecord = BuildRescueRecord(
        target, processId, *processCreationTime, *imagePath, original, stowed, edge_,
        info.rcMonitor, info.rcWork, targetDpi);
    const std::int64_t rescueNow = UnixNow();
    if (pendingRecord.has_value()) pendingRecord->updatedAt = rescueNow;
    if (!pendingRecord.has_value() || !rescueStore_.upsert(*pendingRecord, rescueNow)) {
        Log(L"Rescue record write failed for %p; stow cancelled", target);
        restoreMaximizedPreflight();
        return false;
    }
    if (!SetPropW(target, kStowedProperty, Marker())) {
        Log(L"SetPropW(stow marker) failed for %p: %lu", target, GetLastError());
        rollbackIdentityInstallation();
        return false;
    }
    if (!SetPropW(target, kStowedOwnerProperty, OwnerMarker(GetCurrentProcessId())) ||
        !SetPropW(target, kStowedTokenProperty, TokenMarker(sessionToken))) {
        Log(L"SetPropW(stow identity) failed for %p: %lu", target, GetLastError());
        rollbackIdentityInstallation();
        return false;
    }
    if (const auto startTime = ProcessStartTime(GetCurrentProcessId()); startTime.has_value()) {
        if (!SetPropW(target, kStowedOwnerStartProperty, OwnerStartMarker(*startTime))) {
            Log(L"SetPropW(stow owner start) failed for %p: %lu", target, GetLastError());
            rollbackIdentityInstallation();
            return false;
        }
    }

    // Install the in-memory session before the first visible side effect. The
    // timer can tick as soon as the indicator is shown, and an initial stow
    // animation must therefore be indistinguishable from a normal managed
    // session to HasValidTarget().
    initializeManagedState();

    const auto rollbackStow = [&](const wchar_t* operation) {
        if (!MoveTarget(original, operation)) {
            retainRecoveryState();
            if (!ShowIndicator(stowed, info.rcWork, targetDpi)) {
                Log(L"Could not show recovery indicator for %p", target);
            }
            indicatorRecoveryPending_ = true;
            indicatorRetryAt_ = GetTickCount64();
            return;
        }

        // The preflight temporarily left a maximized target so the stow move
        // could take effect. A failed initial transaction must not silently
        // downgrade that user state to a normal window.
        const bool maximizedRestored = restoreMaximizedPreflight();
        const HANDLE ownerStart = GetPropW(target, kStowedOwnerStartProperty);
        const bool markerRemoved = RemoveStowProperties(target);
        if (markerRemoved && RemoveCurrentRescue()) {
            indicator_.Hide();
            indicatorRecoveryPending_ = false;
            indicatorRetryAt_ = 0;
            ClearStowedState(true);
            Log(L"Stow rollback completed for %p%s", target,
                maximizedRestored ? L"" : L"; maximize state could not be restored");
            return;
        }

        // Keep a usable in-memory entry when cleanup is partial. The marker is
        // the gate for deleting the rescue record: if it did not disappear,
        // preserve both; if rescue deletion failed after marker removal, put
        // the marker back before retaining the session.
        if (!markerRemoved || rescueRecord_.has_value()) {
            if (!RestoreStowProperties(target, Marker(), GetCurrentProcessId(), sessionToken_,
                                       ownerStart)) {
                Log(L"Could not restore partial stow identity for %p", target);
            }
        }
        retainRecoveryState();
        rescueCleanupPending_ = true;
        if (!ShowIndicator(stowed, info.rcWork, targetDpi)) {
            Log(L"Could not show partial-rollback indicator for %p", target);
        }
        Log(L"Stow rollback for %p completed with cleanup pending%ls", target,
            maximizedRestored ? L"" : L"; maximize state could not be restored");
    };

    // Keep the entry visible while the target slides away. This makes the
    // first-use interaction match expand/collapse: the edge surface is the
    // stable handle for the whole managed transition.
    if (!ShowIndicator(stowed, info.rcWork, targetDpi)) {
        rollbackStow(L"stow indicator rollback");
        Log(L"Stow cancelled because the edge indicator could not be shown for %p", target);
        return false;
    }

    if (config_.slideDurationMs > 0 && !MatchesRect(original, stowed) &&
        StartAnimatedMove(stowed, info.rcWork, AnimationKind::stowing, false)) {
        Log(L"Initial stow animation started for %p", target);
        return true;
    }

    if (!MoveTarget(stowed, L"stow")) {
        Log(L"SetWindowPos(stow) failed for %p: %lu", target, GetLastError());
        rollbackStow(L"stow rollback");
        return false;
    }

    RECT actual{};
    if (!GetWindowRectChecked(target, actual) || !MatchesRect(actual, stowed)) {
        Log(L"Stow verification failed for %p; attempting rollback", target);
        rollbackStow(L"stow verification rollback");
        return false;
    }

    CancelAnimation();
    CommitStowed(stowed, info.rcWork);
    return true;
}

}  // namespace ledge::native

#pragma once

#include <windows.h>

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "EdgeIndicator.h"
#include "PinControl.h"
#include "ledge/core.hpp"
#include "ledge/rescue_store.hpp"
#include "ledge/update_handoff_store.hpp"

namespace ledge::native {

class WindowController final {
public:
    WindowController(EdgeIndicator& indicator, ledge::core::RescueStore& rescueStore,
                     AppConfig& config);
    ~WindowController();

    bool InitializePinControl(HINSTANCE instance, HWND owner);

    // Carry a coordinator's admission identity into the stow transaction.
    // This rejects an HWND that was reused after its allowlist check.
    bool Stow(HWND target, DWORD expectedProcessId = 0,
              ULONGLONG expectedProcessCreationTime = 0);
    bool StowIfNearEdge(HWND target, DWORD expectedProcessId = 0,
                        ULONGLONG expectedProcessCreationTime = 0,
                        bool allowAutomaticSnap = true);
    bool ReplayPending();
    // Capture the stable session state before an update-induced process exit.
    // The Core store owns durability; this class only supplies the live HWND
    // identity and geometry snapshot.
    std::optional<ledge::core::UpdateHandoffRecord> CaptureUpdateHandoff(
        std::size_t order, bool temporary = false) const;
    // Check the complete live HWND/process identity without changing state.
    // Used before consuming a duplicate handoff that rescue replay already
    // materialized.
    bool MatchesUpdateHandoffIdentity(
        const ledge::core::UpdateHandoffRecord& record) const;
    // Rehydrate a record after the replacement process has started. This path
    // never activates the target and never consumes the handoff record itself.
    bool RestoreFromUpdateHandoff(
        const ledge::core::UpdateHandoffRecord& record);
    // Maintenance may discard only a record whose exact HWND identity is
    // proven to be a mismatch. Unavailable/unknown identity stays pending.
    bool DiscardUnreplayableRescueForMaintenance();
    bool Restore(bool requestFocus = true);
    bool ToggleIndicator();
    bool ToggleTaskbar();
    bool TogglePinned();
    bool CollapseExplicitly();
    void HandleIndicatorClick();
    bool RepositionStowed(bool allowDuringSettling = false);
    // Audits the current visible frame and may rehome it when the geometry
    // authority is still settling. Returns true when the session remains
    // valid or has been released cleanly.
    bool AuditStowedGeometry();
    void BeginGeometrySettling(ULONGLONG until) noexcept;
    void HandleIndicatorHover(bool entering);
    void HandleIndicatorPointerExited();
    void HandleMoveSizeStarted(HWND target, ULONG_PTR eventToken = 0,
                               bool isMouseDrag = true);
    void Tick();
    bool NeedsFastTick() const noexcept {
        return animation_.has_value() || indicator_.NeedsFastTick() || pinControl_.NeedsFastTick();
    }
    void HandleForeground(HWND window, bool revealAuthorized = false);
    void HandleDestroyed(HWND target, ULONG_PTR sessionToken);
    // Ledge manages this window at an edge, collapsed or expanded.
    bool IsStowed() const { return placement_ != Placement::floating; }
    // Include in-flight stow/expand/collapse transactions so an update cannot
    // silently omit a session that is between its logical states. Capture will
    // reject the unstable state and fail closed.
    bool HasUpdateHandoffState() const noexcept {
        return target_ != nullptr &&
               (IsStowed() || animation_.has_value() ||
                rescueRecord_.has_value() || maximizedSuspended_);
    }
    bool HasCleanupPending() const noexcept {
        return rescueCleanupPending_ && target_ != nullptr && IsWindow(target_) != FALSE;
    }
    bool RetryPendingCleanup();
    bool IsUserMoveInProgress() const noexcept { return userMoveInProgress_; }
    // A collapsing transition is no longer an active expanded surface. This
    // keeps sibling arbitration and tray state tied to the stable visual
    // state instead of whichever HWND happened to start collapsing first.
    // A maximized target is not an edge surface at all: reporting it as
    // expanded would let ClearExpandedSiblings collapse a legitimate sibling
    // to make room for a window that already owns the whole monitor.
    bool IsExpanded() const {
        return !maximizedSuspended_ && geometryRestoreRetryAt_ == 0 && IsExpandedPlacement() &&
               (!animation_.has_value() ||
                             animation_->kind != AnimationKind::collapsing);
    }
    bool IsPinned() const { return pinned_; }
    COLORREF accentColor() const noexcept { return indicator_.accentColor(); }
    bool IsIndicatorVisible() const noexcept {
        return indicator_.hwnd() != nullptr && IsWindowVisible(indicator_.hwnd()) != FALSE;
    }
    HWND target() const { return target_; }
    ULONG_PTR sessionToken() const noexcept { return sessionToken_; }
    bool IsOwnWindow(HWND window) const noexcept {
        return window != nullptr &&
               (IsLedgeOwnedWindow(window) || window == indicator_.hwnd() ||
                window == pinControl_.hwnd());
    }
    static bool IsUsableTarget(HWND window, HWND ownMessageWindow, HWND indicator);
    static std::optional<ledge::core::Edge> SnapEdgeForWindow(
        HWND window, HWND ownMessageWindow, HWND indicator,
        RECT* frame = nullptr, RECT* workArea = nullptr);
    static bool IsLedgeOwnedWindow(HWND window) noexcept;
    const std::string& identity() const { return targetImagePath_; }
    ledge::core::Edge edge() const { return edge_; }
    const RECT& stowedRect() const { return stowedRect_; }
    ULONG_PTR DestroyEventToken(HWND window) const noexcept;
    ULONG_PTR EventToken(HWND window) const noexcept;
    bool MatchesEventToken(HWND window, ULONG_PTR eventToken) const noexcept;

private:
    enum class AnimationKind { stowing, expanding, collapsing };
    // One value instead of two flags: "expanded but not stowed" cannot be
    // stored. The logical placement changes when a transition starts; the
    // physical frame follows through animation_.
    enum class Placement { floating, stowed, expanded };
    // Raw logical placement. IsExpanded() additionally hides suspended and
    // collapsing states from callers outside the controller.
    bool IsExpandedPlacement() const noexcept { return placement_ == Placement::expanded; }
    // Leaves a floating session floating: the old flag write never stowed.
    void ClearExpandedPlacement() noexcept {
        if (placement_ == Placement::expanded) placement_ = Placement::stowed;
    }
    // The placement RestoreIndicatorAfterMinimize puts back after unminimize.
    // A minimize releases the session instead of suspending an in-flight
    // transition, so there are no stowing or collapsing variants.
    enum class MinimizedRestore { collapsed, expanded, expanding };

    struct AnimationState {
        std::uint64_t generation = 0;
        std::uint64_t id = 0;
        AnimationKind kind = AnimationKind::expanding;
        RECT source{};
        RECT target{};
        RECT workArea{};
        RECT previousStowedRect{};
        RECT previousExpandedRect{};
        double startedAt = 0.0;
        // Settings can change while the timer is ticking, but an in-flight
        // transition must remain continuous and deterministic.
        double durationSeconds = 0.0;
        ledge::core::AnimationStyle animationStyle = ledge::core::AnimationStyle::classic;
        bool afterReveal = false;
        // Explicit coordinator collapse may temporarily release a user pin so
        // the one-expanded-per-edge invariant can be enforced. If the async
        // landing fails, restore that intent instead of treating the failed
        // operation as a successful unpin.
        bool restorePinnedOnFailure = false;
        std::optional<ledge::core::RescueRecord> previousRescue;
    };

    static bool HandOffForeground(HWND window, HWND focus) noexcept;
    static bool ActivateTargetForReveal(HWND target) noexcept;
    static bool GetWindowRectChecked(HWND window, RECT& rect);
    static HANDLE Marker() noexcept;
    static BOOL CALLBACK FindFocusCandidateCallback(HWND window, LPARAM parameter);
    static std::vector<HWND> FindFocusCandidates(HWND excluded, HWND ownMessageWindow,
                                                 HWND indicator, DWORD preferredProcessId);
    static bool IsFullscreenFrame(const RECT& frame, const RECT& monitor) noexcept;
    static bool IsTransientPopupOwnedByTarget(HWND popup, HWND target) noexcept;
    static bool IsTargetRelatedTransientWindow(HWND window, HWND target) noexcept;
    static bool IsPopupLikeWindow(HWND window) noexcept;
    // Desktop and taskbar windows: never a target, never a target transient.
    static bool IsShellSurface(HWND window) noexcept;
    static bool IsCursorOverWindow(HWND window, const POINT& cursor) noexcept;
    bool IsTargetProcessWindow(HWND window) const noexcept;
    bool IsManagedTransientForeground(HWND window) const noexcept;
    ledge::core::ExpandedWatchActivity SampleAppActivity(
        HWND foreground, const POINT& cursor, bool mouseInside, ULONGLONG now) noexcept;
    bool TargetOwnsMonitor() const;
    bool LeaveMaximizeState();
    // Leaves the maximize state of an explicit target (the stow path works on
    // a HWND before the session switches to it).
    bool LeaveMaximizeStateFor(HWND target);
    void SuspendMaximizedTarget();
    bool ResumeMaximizedTarget();
    void CancelMaximizedSuspensionForUserMove() noexcept;
    static bool IsHoverSuppressed() noexcept;
    static ULONG_PTR NextSessionToken() noexcept;
    bool StowAtEdge(HWND target, std::optional<ledge::core::Edge> requestedEdge,
                    DWORD expectedProcessId = 0,
                    ULONGLONG expectedProcessCreationTime = 0);
    bool HasValidTarget() const;
    bool RepairTargetIdentityIfSafe(bool& conflict);
    void RememberAuthoredMove(const RECT& destination) noexcept;
    bool IsMatchingAuthoredMove(bool isMouseDrag) const noexcept;
    bool ReleaseInPlace(const RECT& current);
    bool ReleaseAfterGeometryFailure(const RECT& current);
    bool ReStowAfterUserMove(HWND target, ledge::core::Edge edge);
    bool ReconcileUserResize(const RECT& current, const RECT& display, const RECT& workArea);
    void HandleMinimizedTarget();
    void RequestRevealAfterMinimize();
    void RestoreIndicatorAfterMinimize();
    void RestoreIndicatorAfterUserMove();
    void RetryMinimizedExpand();
    void ScheduleMinimizedPlacementRetry(const RECT& destination,
                                         const RECT& screenBasis) noexcept;
    void RetryMinimizedPlacementIfNeeded();
    bool ShowIndicator(const RECT& frame, const RECT& workArea, UINT dpi);
    void EnterGeometryRecovery(const RECT& workArea, UINT dpi);
    void HandleIndicatorWindowDestroyed() noexcept;
    void RetryIndicatorIfNeeded();
    void RetryFocusReturnIfNeeded();
    void ScheduleFocusReturnRetry() noexcept;
    void CancelMinimizedSuspensionForUserMove() noexcept;
    void ScheduleRepositionRetry() noexcept;
    bool ResolveRestoreRect(RECT& rect) const;
    HMONITOR AcceptedStowedMonitor() const;
    bool Expand(bool afterReveal);
    bool Collapse(bool restorePinnedOnFailure = false);
    bool MoveTarget(const RECT& destination, const wchar_t* operation);
    bool MoveMinimizedPlacement(const RECT& destination, const RECT& screenBasis,
                                const wchar_t* operation);
    bool StartAnimatedMove(const RECT& destination, const RECT& workArea,
                           AnimationKind kind, bool afterReveal,
                           std::optional<ledge::core::RescueRecord> previousRescue = {},
                           bool restorePinnedOnFailure = false);
    bool TickAnimation();
    void CommitExpanded(const RECT& destination, const RECT& workArea, bool afterReveal);
    void CommitCollapsed(const RECT& destination, const RECT& workArea);
    void CommitStowed(const RECT& destination, const RECT& workArea);
    void FinishAnimation(const AnimationState& state);
    void HandleAnimationFailure(const AnimationState& state);
    void CancelAnimation() noexcept;
    bool IsAnimationCurrent(const AnimationState& state) const noexcept;
    bool PersistCurrentRescue(const RECT& stowed, const RECT& display, const RECT& work,
                              UINT dpi);
    bool RestorePreviousRescue(
        const std::optional<ledge::core::RescueRecord>& previousRescue);
    void ScheduleRescueRollback(const ledge::core::RescueRecord& record);
    bool RetryPendingRescueRollback();
    bool DiscardUnreplayableRescue();
    bool RemoveCurrentRescue();
    bool ReturnFocus();
    void ClearStowedState(bool forgetRescueRecord = false);

    EdgeIndicator& indicator_;
    PinControl pinControl_;
    ledge::core::RescueStore& rescueStore_;
    AppConfig& config_;
    HWND ownMessageWindow_ = nullptr;
    HWND target_ = nullptr;
    DWORD targetProcessId_ = 0;
    ULONGLONG targetProcessCreationTime_ = 0;
    std::string targetImagePath_;
    RECT originalRect_{};
    RECT stowedRect_{};
    RECT expandedRect_{};
    ledge::core::Edge edge_ = ledge::core::Edge::right;
    Placement placement_ = Placement::floating;
    // The stow had to leave the maximize state (SetWindowPos cannot move a
    // maximized HWND); reveal puts that state back.
    //
    // This is a snapshot of the STOW INSTANT: "the window was maximized when it
    // was stowed". Written only by StowAtEdge() through
    // initializeManagedState(), read only by Restore().
    //
    // Any later change of the maximize state by the user invalidates it:
    // SuspendMaximizedTarget() and ResumeMaximizedTarget() both clear it,
    // because a fresh user choice must not be overwritten by a stale snapshot -
    // the same rule that keeps an old frame from winning against a user drag.
    // That is also why this field and maximizedSuspended_ are mutually
    // exclusive: at most one of the two is ever set.
    bool stowedFromMaximize_ = false;
    bool hoverPending_ = false;
    double hoverStartedAt_ = 0.0;
    bool indicatorHoverLocked_ = false;
    bool pinned_ = false;
    ULONG_PTR sessionToken_ = 0;
    UINT targetDpi_ = USER_DEFAULT_SCREEN_DPI;
    ULONGLONG dpiRetryAt_ = 0;
    ULONGLONG stowedGeometryAuditAt_ = 0;
    ULONGLONG geometrySettlingUntil_ = 0;
    int geometryUnresolvedRounds_ = 0;
    int geometryCorrectionFights_ = 0;
    bool geometryCorrectionPending_ = false;
    // Nonzero: corrections have stopped; retain the session until a reachable
    // restore is verified. The tray can still request an immediate restore.
    ULONGLONG geometryRestoreRetryAt_ = 0;
    ledge::core::ExpandedWatchPolicy expandedWatch_;
    // Foreground changes arrive asynchronously. Keep only a short-lived
    // candidate so an opening/closing target-owned popup is unknown rather
    // than incorrectly treated as a different application.
    HWND transientForeground_ = nullptr;
    ULONGLONG transientForegroundUntil_ = 0;
    HWND focusReturnWindow_ = nullptr;
    bool focusReturnPending_ = false;
    ULONGLONG focusReturnRetryAt_ = 0;
    int focusReturnRetryCount_ = 0;
    std::optional<ledge::core::RescueRecord> rescueRecord_;
    // A transition can fail after the new rescue payload is durable but before
    // the old payload is restored. Keep that rollback explicit and retry it;
    // rescueCleanupPending_ is reserved for marker/file cleanup, not rollback.
    std::optional<ledge::core::RescueRecord> rescueRollbackPending_;
    // A transition can also need to roll back to the absence of a rescue
    // record. Keep that distinct from session cleanup, which removes HWND
    // markers and releases the controller.
    bool rescueRollbackRemovalPending_ = false;
    std::optional<ledge::core::RescueRecord> rescueRollbackRemovalExpected_;
    ULONGLONG rescueRollbackRetryAt_ = 0;
    bool rescueCleanupPending_ = false;
    bool userMoveInProgress_ = false;
    RECT authoredMoveRect_{};
    ULONGLONG authoredMoveUntil_ = 0;
    ULONGLONG userMoveStartedAt_ = 0;
    bool userMoveIsMouseDrag_ = false;
    RECT userMoveStartRect_{};
    bool userMoveStartValid_ = false;
    bool indicatorRecoveryPending_ = false;
    ULONGLONG identityRepairRetryAt_ = 0;
    int identityRepairAttempts_ = 0;
    ULONGLONG indicatorRetryAt_ = 0;
    bool repositionRecoveryPending_ = false;
    ULONGLONG repositionRetryAt_ = 0;
    // Display/DPI recovery can outlive the interrupted animation. Keep the
    // user's original intent until the authoritative rehome succeeds.
    bool repositionFocusReturnPending_ = false;
    bool repositionExpandRetryPending_ = false;
    bool repositionExpandRetryAfterReveal_ = false;
    bool indicatorHiddenForMinimize_ = false;
    // A maximized (or monitor-owning fullscreen) target keeps its live session
    // and rescue identity but has no edge surface to offer: geometry
    // corrections would fight the user's own maximize, and the rail would
    // point at a frame that is not at the edge. Cleared when the user restores
    // a normal frame, which puts the window back at its managed placement.
    //
    // This is the class's live maximize state; the other one is
    // stowedFromMaximize_ (declared above), a stow-time snapshot. They are
    // mutually exclusive - Suspend/Resume clear the snapshot because the user
    // has just redefined the maximize state, and at most one of the two fields
    // is ever set:
    //  - maximizedSuspended_ = "the managed target is maximized RIGHT NOW".
    //    Set by SuspendMaximizedTarget() from Tick() and from the move-size-end
    //    that lands maximized/fullscreen; cleared by ResumeMaximizedTarget()
    //    (normal frame again), by a user drag
    //    (CancelMaximizedSuspensionForUserMove), by an explicit Restore(), and
    //    with the session by ClearStowedState()/initializeManagedState().
    //  - stowedFromMaximize_ = "the window was maximized WHEN STOWED" (see that
    //    field).
    // Contract, as ruled in COORDINATION 12.6 (2026-09-10; the closure gate
    // exercises both halves):
    //  (1) Stow a maximized window and put it back without touching its
    //      maximize state: Restore() leaves the maximize state, moves to the
    //      stow-time frame, re-applies SW_MAXIMIZE, and releases.
    //  (2) The user maximizes or restores the window after the stow: the
    //      snapshot is already gone, so "put back" returns an ordinary
    //      un-maximized managed frame at ResolveRestoreRect().
    bool maximizedSuspended_ = false;
    // A reveal arrived while the target was minimized. Unminimize restores the
    // collapsed frame and replays the expand from there.
    bool minimizedRevealQueued_ = false;
    RECT minimizedRestoreRect_{};
    bool minimizedRestoreRectValid_ = false;
    bool minimizedAfterReveal_ = false;
    bool minimizedWasPinned_ = false;
    bool minimizedExpandRetryPending_ = false;
    bool minimizedExpandRetryAfterReveal_ = false;
    int minimizedExpandRetryCount_ = 0;
    bool minimizedPlacementRetryPending_ = false;
    RECT minimizedPlacementRetryDestination_{};
    RECT minimizedPlacementRetryBasis_{};
    int minimizedPlacementRetryCount_ = 0;
    ULONGLONG minimizedPlacementRetryAt_ = 0;
    std::optional<AnimationState> animation_;
    std::uint64_t animationGeneration_ = 0;
    std::uint64_t nextAnimationId_ = 0;

public:
    void SetOwnMessageWindow(HWND window) { ownMessageWindow_ = window; }
};

}

// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for controller lifetime, target identity and focus-candidate queries, foreground activity sampling for the expanded watcher, maximize and fullscreen suspension
// [POS]: the entry file of the WindowController split; sibling WindowController*.cpp files hold the other method groups
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

WindowController::WindowController(EdgeIndicator& indicator, ledge::core::RescueStore& rescueStore,
                                   AppConfig& config)
    : indicator_(indicator), rescueStore_(rescueStore), config_(config) {
    indicator_.SetWindowDestroyedHandler([this] {
        HandleIndicatorWindowDestroyed();
    });
}

WindowController::~WindowController() {
    indicator_.SetWindowDestroyedHandler({});
    pinControl_.Destroy();
}

bool WindowController::InitializePinControl(HINSTANCE instance, HWND owner) {
    return pinControl_.Create(instance, owner, [this] {
        TogglePinned();
    });
}

bool WindowController::IsUsableTarget(HWND window, HWND ownMessageWindow, HWND indicator) {
    window = TopLevelWindow(window);
    if (!window || !IsWindow(window) || window == ownMessageWindow || window == indicator) return false;
    if (!IsWindowVisible(window) || IsIconic(window)) return false;

    if (IsLedgeOwnedWindow(window)) return false;

    RECT frame{};
    if (!GetWindowRect(window, &frame) || !HasVisibleMonitorIntersection(frame)) return false;

    const LONG_PTR extendedStyle = GetWindowLongPtrW(window, GWL_EXSTYLE);
    const LONG_PTR style = GetWindowLongPtrW(window, GWL_STYLE);
    if (GetAncestor(window, GA_ROOT) != window || GetWindow(window, GW_OWNER) != nullptr ||
        (extendedStyle & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0 ||
        (style & WS_DISABLED) != 0 || !IsWindowEnabled(window)) {
        return false;
    }

    DWORD processId = 0;
    GetWindowThreadProcessId(window, &processId);
    if (processId == GetCurrentProcessId()) return false;

    return !IsShellSurface(window);
}

bool WindowController::IsShellSurface(HWND window) noexcept {
    return ClassIs(window, L"Progman") || ClassIs(window, L"WorkerW") ||
           ClassIs(window, L"Shell_TrayWnd") || ClassIs(window, L"Shell_SecondaryTrayWnd");
}

bool WindowController::IsTransientPopupOwnedByTarget(HWND popup, HWND target) noexcept {
    if (!popup || !target || popup == target || !IsWindow(popup) ||
        !IsWindowVisible(popup) || IsIconic(popup)) {
        return false;
    }

    const LONG_PTR style = GetWindowLongPtrW(popup, GWL_STYLE);
    const LONG_PTR exStyle = GetWindowLongPtrW(popup, GWL_EXSTYLE);
    const bool isChild = (style & WS_CHILD) != 0;
    const bool isPopup = (style & WS_POPUP) != 0;
    // WeChat also uses top-level tool/no-activate surfaces for confirmation
    // affordances. They are not WS_POPUP, but are still transient when their
    // owner/root-owner points at the managed target.
    const bool isAuxiliaryPopup =
        (exStyle & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0;
    if (!isChild && !isPopup && !isAuxiliaryPopup) return false;

    DWORD popupProcessId = 0;
    DWORD targetProcessId = 0;
    const DWORD popupThread = GetWindowThreadProcessId(popup, &popupProcessId);
    const DWORD targetThread = GetWindowThreadProcessId(target, &targetProcessId);
    if (popupThread == 0 || targetThread == 0 || popupProcessId == 0 ||
        targetProcessId == 0) {
        return false;
    }
    const bool sameProcess = popupProcessId == targetProcessId;

    constexpr DWORD kMenuModeFlags = GUI_INMENUMODE | GUI_POPUPMENUMODE |
        GUI_SYSTEMMENUMODE;

    const auto rootOrOwnerMatches = [target](HWND candidate) noexcept {
        return candidate == target ||
               (candidate && (GetAncestor(candidate, GA_ROOT) == target ||
                              GetAncestor(candidate, GA_ROOTOWNER) == target));
    };

    // Child/custom panels normally retain the target in their ancestor/owner
    // chain. A standard #32768 menu is different: Windows may expose the
    // menu owner only through GUITHREADINFO, with no useful popup owner chain.
    // Treat either form as equivalent ownership evidence, but do not use an
    // owner chain from a different process without GUI-thread evidence.
    const bool popupOwned = sameProcess && rootOrOwnerMatches(popup);
    const auto hasTargetMenuEvidence = [&](DWORD thread) noexcept {
        if (thread == 0) return false;
        GUITHREADINFO info{};
        info.cbSize = sizeof(info);
        if (!GetGUIThreadInfo(thread, &info)) return false;

        const bool menuOwnerMatches = rootOrOwnerMatches(info.hwndMenuOwner);
        // hwndCapture == popup only proves that this HWND owns capture. It does
        // not prove WHICH target owns the popup, so keep the direct-capture path
        // behind popupOwned; otherwise a query for another managed target could
        // accept the same globally-captured menu.
        const bool captureMatches = rootOrOwnerMatches(info.hwndCapture) ||
                                    (info.hwndCapture == popup && popupOwned);
        const bool inMenuMode = (info.flags & kMenuModeFlags) != 0;
        return (inMenuMode && (menuOwnerMatches || popupOwned)) || captureMatches;
    };

    // WeChat can create a popup on a helper GUI thread while menu tracking is
    // published on the main window's thread. Inspect both before declaring the
    // foreground HWND unrelated. A cross-process popup is admitted only when
    // the GUI state explicitly points back to this target.
    if (hasTargetMenuEvidence(popupThread)) return true;
    if (!ClassIs(popup, L"#32768")) return false;
    return targetThread != popupThread && hasTargetMenuEvidence(targetThread);
}

bool WindowController::IsTargetRelatedTransientWindow(HWND window, HWND target) noexcept {
    if (!window || !target || window == target || !IsWindow(window)) return false;

    const LONG_PTR style = GetWindowLongPtrW(window, GWL_STYLE);
    const LONG_PTR exStyle = GetWindowLongPtrW(window, GWL_EXSTYLE);
    const bool popupStyle = (style & (WS_CHILD | WS_POPUP)) != 0 ||
                            ClassIs(window, L"#32768");
    const bool auxiliaryPopupStyle =
        (exStyle & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0;

    DWORD windowProcessId = 0;
    DWORD targetProcessId = 0;
    const DWORD windowThread = GetWindowThreadProcessId(window, &windowProcessId);
    const DWORD targetThread = GetWindowThreadProcessId(target, &targetProcessId);
    if (windowThread == 0 || targetThread == 0 || windowProcessId == 0 ||
        targetProcessId == 0) {
        return false;
    }
    const bool sameProcess = windowProcessId == targetProcessId;

    // Deliberately omit visibility here: the foreground event can arrive while
    // a popup is still publishing its final style/visibility. The caller adds
    // a short grace window and requires cursor/menu evidence for steady state.
    const auto rootOrOwnerMatches = [target](HWND candidate) noexcept {
        return candidate == target ||
               (candidate && (GetAncestor(candidate, GA_ROOT) == target ||
                              GetAncestor(candidate, GA_ROOTOWNER) == target));
    };
    const auto hasTargetGuiEvidence = [&](DWORD thread) noexcept {
        if (thread == 0) return false;
        GUITHREADINFO info{};
        info.cbSize = sizeof(info);
        return GetGUIThreadInfo(thread, &info) != FALSE &&
               (rootOrOwnerMatches(info.hwndMenuOwner) ||
                rootOrOwnerMatches(info.hwndCapture));
    };

    // A plain owner/ancestor link is not enough here: persistent tool panes
    // often use the target as owner too. A tool/no-activate surface is a
    // stronger transient signal, but only when it is explicitly rooted in the
    // target process/window. Otherwise require live menu/capture evidence;
    // the bounded shape/cursor fallback below handles the opening race.
    const bool targetOwnedAuxiliary = auxiliaryPopupStyle &&
                                      rootOrOwnerMatches(window);
    if (!popupStyle && !targetOwnedAuxiliary) return false;
    if (sameProcess && targetOwnedAuxiliary) return true;
    if (hasTargetGuiEvidence(windowThread)) return true;
    // A standard menu may have no useful owner chain on its own thread. The
    // target thread is a safe fallback only when GUI state identifies target.
    return targetThread != windowThread && hasTargetGuiEvidence(targetThread) &&
           (sameProcess || ClassIs(window, L"#32768"));
}

bool WindowController::IsPopupLikeWindow(HWND window) noexcept {
    if (!window || !IsWindow(window)) return false;
    const LONG_PTR style = GetWindowLongPtrW(window, GWL_STYLE);
    const LONG_PTR exStyle = GetWindowLongPtrW(window, GWL_EXSTYLE);
    return (style & (WS_CHILD | WS_POPUP)) != 0 ||
           (exStyle & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0 ||
           ClassIs(window, L"#32768");
}

bool WindowController::IsCursorOverWindow(HWND window, const POINT& cursor) noexcept {
    RECT frame{};
    return window && GetWindowRect(window, &frame) && PtInRect(&frame, cursor) != FALSE;
}

bool WindowController::IsTargetProcessWindow(HWND window) const noexcept {
    if (!window || !target_ || targetProcessId_ == 0) return false;
    DWORD processId = 0;
    return GetWindowThreadProcessId(window, &processId) != 0 &&
           processId == targetProcessId_;
}

bool WindowController::IsManagedTransientForeground(HWND window) const noexcept {
    if (!window || window == ownMessageWindow_ ||
        window == indicator_.hwnd() || window == pinControl_.hwnd()) {
        return false;
    }
    return IsTransientPopupOwnedByTarget(window, target_);
}

ledge::core::ExpandedWatchActivity WindowController::SampleAppActivity(
    HWND foreground, const POINT& cursor, bool mouseInside, ULONGLONG now) noexcept {
    const auto clearCandidate = [this] {
        transientForeground_ = nullptr;
        transientForegroundUntil_ = 0;
    };
    if (foreground == target_) {
        clearCandidate();
        return ledge::core::ExpandedWatchActivity::active;
    }
    if (!foreground || !target_) {
        if (target_ && transientForeground_ && now <= transientForegroundUntil_) {
            return ledge::core::ExpandedWatchActivity::unknown;
        }
        clearCandidate();
        return ledge::core::ExpandedWatchActivity::inactive;
    }

    // App activity is a process-level concept, not a main-HWND equality test.
    // WeChat creates several top-level windows for menus, confirmations and
    // notification affordances, so a foreground HWND from the target process
    // keeps the app active. It counts as a transient, which suspends
    // pointer-outside collapse, only while the pointer is in the safety
    // rectangle or on that surface. Without the pointer condition the Edge
    // download bubble (Ctrl+J) held the window open forever after the
    // pointer left (Windows VM, 2026-11-25). Another main window of the same
    // process is neither popup-shaped nor owned by the target, so the pointer
    // on it does not count.
    if (IsTargetProcessWindow(foreground)) {
        clearCandidate();
        const bool targetSurface = IsPopupLikeWindow(foreground) ||
                                   GetAncestor(foreground, GA_ROOTOWNER) == target_;
        const bool pointerOnSurface =
            mouseInside || (targetSurface && IsCursorOverWindow(foreground, cursor));
        return pointerOnSurface ? ledge::core::ExpandedWatchActivity::transient
                                : ledge::core::ExpandedWatchActivity::active;
    }

    if (IsManagedTransientForeground(foreground)) {
        transientForeground_ = foreground;
        transientForegroundUntil_ = now + kTransientPopupGraceMs;
        return ledge::core::ExpandedWatchActivity::transient;
    }

    if (IsTargetRelatedTransientWindow(foreground, target_)) {
        if (transientForeground_ != foreground) {
            transientForeground_ = foreground;
            transientForegroundUntil_ = now + kTransientPopupGraceMs;
        }
        const bool cursorOwnsPopup = IsCursorOverWindow(foreground, cursor);
        if (cursorOwnsPopup || mouseInside) {
            // Pointer interaction is stronger than a one-shot foreground event;
            // keep the grace alive while the user is still on the verified
            // managed surface.
            transientForegroundUntil_ = now + kTransientPopupGraceMs;
            return ledge::core::ExpandedWatchActivity::transient;
        }
        if (now <= transientForegroundUntil_) {
            return ledge::core::ExpandedWatchActivity::unknown;
        }
        clearCandidate();
        return ledge::core::ExpandedWatchActivity::inactive;
    }

    // Opening/closing can race both GetGUIThreadInfo and the popup's owner
    // chain. Admit only a popup/toolwindow-shaped foreground HWND, never a
    // normal overlapped window. Fresh pointer evidence keeps the sample
    // target-owned/unknown. While the
    // pointer remains in the managed safety rectangle, fail open even for a
    // helper-process popup: collapsing then would strand the target behind the
    // menu. Once the pointer leaves, the unverified popup gets bounded grace.
    // The desktop (Progman) is WS_POPUP and covers the whole monitor, so the
    // pointer is always "on" it. Admitting it would keep the window expanded
    // until focus moved to another application.
    const bool popupCandidate = IsPopupLikeWindow(foreground) && !IsShellSurface(foreground) &&
        foreground != ownMessageWindow_ && foreground != indicator_.hwnd() &&
        foreground != pinControl_.hwnd() && !IsLedgeOwnedWindow(foreground);
    const bool cursorOwnsPopup = popupCandidate && IsCursorOverWindow(foreground, cursor);
    if (popupCandidate && (cursorOwnsPopup || mouseInside)) {
        transientForeground_ = foreground;
        transientForegroundUntil_ = now + kTransientPopupGraceMs;

        // Pointer interaction is live application evidence even when a helper
        // process owns the transient HWND. Treat it as managed interaction while
        // the pointer remains on the popup or safety rectangle; only post-leave
        // uncertainty uses the bounded grace below.
        return ledge::core::ExpandedWatchActivity::transient;
    }

    if (transientForeground_ &&
        (foreground == transientForeground_ || foreground == nullptr) &&
        now <= transientForegroundUntil_) {
        return ledge::core::ExpandedWatchActivity::unknown;
    }
    clearCandidate();
    return ledge::core::ExpandedWatchActivity::inactive;
}

bool WindowController::IsLedgeOwnedWindow(HWND window) noexcept {
    if (!window || !IsWindow(window)) return false;
    if (ClassIs(window, kMessageWindowClass) || ClassIs(window, kIndicatorWindowClass) ||
        ClassIs(window, kPinControlWindowClass)) {
        return true;
    }

    DWORD processId = 0;
    if (GetWindowThreadProcessId(window, &processId) == 0 || processId == 0) return false;
    if (processId == GetCurrentProcessId()) return true;

    try {
        const auto imagePath = ProcessImagePath(processId);
        return imagePath.has_value() &&
               (EqualsExecutableName(*imagePath, "Ledge.exe") ||
                EqualsExecutableName(*imagePath, "LedgeNative.exe") ||
                EqualsExecutableName(*imagePath, "LedgeSettings.exe"));
    } catch (...) {
        // Window admission is deliberately conservative when the process
        // query cannot be completed. The caller still applies the normal
        // HWND/style/visibility checks, but this helper must not terminate a
        // foreground callback because of an allocation failure.
        return false;
    }
}

// Windows answers an unprivileged SetForegroundWindow by flashing the
// window's taskbar button instead of activating it. Ledge is almost always a
// background process when it hands focus over (hover reveal, collapse timer,
// focus-return retries), and the old direct-call-first path flashed the
// target, and every focus-return candidate after it, on each denial. Call
// SetForegroundWindow only when this thread already owns the foreground, when
// there is none, or while this thread's input queue is attached to the
// foreground thread. A refused attach returns false without touching the
// window, so a denial is silent. Callers still confirm the result with
// GetForegroundWindow: an accepted request can be observed a beat later.
bool WindowController::HandOffForeground(HWND window, HWND focus) noexcept {
    if (!window || !IsWindow(window) || !IsWindowVisible(window) || IsIconic(window)) {
        return false;
    }
    const HWND foreground = GetForegroundWindow();
    if (foreground == window) return true;

    const DWORD currentThread = GetCurrentThreadId();
    const DWORD targetThread = GetWindowThreadProcessId(window, nullptr);
    if (targetThread == 0) return false;
    const DWORD foregroundThread =
        foreground ? GetWindowThreadProcessId(foreground, nullptr) : 0;
    if (!foreground || foregroundThread == currentThread) {
        // Ledge already holds the foreground (its own menu or rail click), or
        // nobody does: the plain request cannot be refused into a flash.
        return SetForegroundWindow(window) != FALSE;
    }
    if (foregroundThread == 0 || targetThread == currentThread) return false;

    // Share input state only for the duration of this call. The target attach
    // is needed for SetActiveWindow/SetFocus on its thread; the foreground
    // attach is what makes SetForegroundWindow a privileged request.
    const bool targetAttached = targetThread != foregroundThread &&
        AttachThreadInput(currentThread, targetThread, TRUE) != FALSE;
    const bool foregroundAttached =
        AttachThreadInput(currentThread, foregroundThread, TRUE) != FALSE;

    bool accepted = false;
    if (foregroundAttached) {
        // SetForegroundWindow raises the window itself. Every extra
        // cross-thread call here is a synchronous message a hung target
        // could stall this UI thread on.
        accepted = SetForegroundWindow(window) != FALSE;
        if (accepted && (targetAttached || targetThread == foregroundThread)) {
            SetActiveWindow(window);
            if (focus) SetFocus(focus);
        }
    }

    if (foregroundAttached) {
        AttachThreadInput(currentThread, foregroundThread, FALSE);
    }
    if (targetAttached) {
        AttachThreadInput(currentThread, targetThread, FALSE);
    }
    return accepted;
}

bool WindowController::ActivateTargetForReveal(HWND target) noexcept {
    if (!target || !IsWindow(target) || !IsWindowVisible(target) || IsIconic(target)) {
        return false;
    }

    // Preserve the app's current child focus when the target is a browser,
    // terminal, editor, or another window whose input owner is not its top
    // level HWND. Falling back to the top-level window is safer than using a
    // stale or unrelated child from another process. This is reveal-only:
    // focus-return paths must continue to respect a newer user foreground
    // choice, which ReturnFocus checks before it hands anything over.
    HWND focusTarget = target;
    const DWORD targetThread = GetWindowThreadProcessId(target, nullptr);
    GUITHREADINFO targetGui{sizeof(targetGui)};
    if (targetThread != 0 && GetGUIThreadInfo(targetThread, &targetGui) && targetGui.hwndFocus &&
        GetAncestor(targetGui.hwndFocus, GA_ROOT) == target) {
        focusTarget = targetGui.hwndFocus;
    }
    return HandOffForeground(target, focusTarget) && GetForegroundWindow() == target;
}

HANDLE WindowController::Marker() noexcept {
    static const HANDLE marker = []() noexcept {
        static int instanceAnchor = 0;
        const ULONG_PTR address = reinterpret_cast<ULONG_PTR>(&instanceAnchor);
        const ULONG_PTR pid = static_cast<ULONG_PTR>(GetCurrentProcessId());
        const ULONG_PTR tick = static_cast<ULONG_PTR>(GetTickCount64());
        ULONG_PTR value = address ^ (pid * static_cast<ULONG_PTR>(0x9E3779B9u)) ^
                          (tick * static_cast<ULONG_PTR>(0x85EBCA6Bu));
        if (value == 0) value = 1;
        return reinterpret_cast<HANDLE>(value);
    }();
    return marker;
}

ULONG_PTR WindowController::NextSessionToken() noexcept {
    static ULONG_PTR next = 0;
    ++next;
    if (next == 0) ++next;
    return next;
}

bool WindowController::IsFullscreenFrame(const RECT& frame, const RECT& monitor) noexcept {
    return IsRectAtLeastAsLarge(frame, monitor);
}

bool WindowController::TargetOwnsMonitor() const {
    if (!target_ || !IsWindow(target_)) return false;

    // IsZoomed() is the precise signal for the maximize the user asked for,
    // whatever produced it: the title-bar button, Win+Up, the taskbar menu, or
    // a drag to the top edge.
    if (IsZoomed(target_)) return true;
    // During an initial stow the visible source can legitimately cover the
    // monitor. Only IsZoomed proves a new maximize until the move settles;
    // inferring fullscreen from that source would cancel the user's stow.
    if (animation_.has_value()) return false;

    HMONITOR monitor = MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    RECT frame{};
    if (!monitor || !GetMonitorInfoW(monitor, &info) ||
        !GetWindowRectChecked(target_, frame) ||
        !IsFullscreenFrame(frame, info.rcMonitor)) {
        return false;
    }
    // An expanded frame may cover the monitor when the taskbar auto-hides, so
    // size alone does not prove fullscreen there. Browser fullscreen (F11,
    // HTML5 video) also drops the caption, and IsZoomed stays false. Without
    // this case the pointer could never leave the frame and the window never
    // collapsed (Edge F11, Windows VM, 2026-11-25).
    if (IsExpandedPlacement()) {
        return (GetWindowLongPtrW(target_, GWL_STYLE) & WS_CAPTION) != WS_CAPTION;
    }
    return true;
}

bool WindowController::LeaveMaximizeState() {
    return LeaveMaximizeStateFor(target_);
}

bool WindowController::LeaveMaximizeStateFor(HWND target) {
    if (!target || !IsWindow(target) || IsIconic(target)) return false;
    if (!IsZoomed(target)) return true;
    // A maximized HWND ignores SetWindowPos as a placement authority: the
    // restore rect moves, the visible frame does not. An explicit Ledge
    // command therefore has to leave the maximize state first, exactly like
    // the minimized reveal path restores an iconic window first.
    ShowWindow(target, SW_RESTORE);
    if (IsZoomed(target)) {
        Log(L"ShowWindow(SW_RESTORE) did not un-maximize managed target %p", target);
        return false;
    }
    return true;
}

void WindowController::SuspendMaximizedTarget() {
    // A maximized or monitor-owning fullscreen window is not an edge-stow
    // surface. Releasing here is what made a window permanently unmanaged
    // after a maximize, and correcting its geometry is a fight against the
    // user's own decision. Keep the session and its durable rescue identity
    // instead, hide the affordance, and resume on the next normal frame; this
    // mirrors the minimized-window suspension.
    // A title-bar click on an already suspended target reports an empty
    // move/size gesture; staying silent keeps this idempotent.
    if (maximizedSuspended_) return;
    CancelAnimation();
    // Maximizing is a newer user focus decision than a queued collapse
    // handoff. It must not activate the old focus-return candidate later.
    focusReturnPending_ = false;
    focusReturnRetryAt_ = 0;
    focusReturnRetryCount_ = 0;
    hoverPending_ = false;
    hoverStartedAt_ = 0;
    indicatorHoverLocked_ = false;
    indicatorRecoveryPending_ = false;
    indicatorRetryAt_ = 0;
    // The maximize explains the frame that the geometry audit was about to
    // count as external intent. Do not carry that fight ledger into the
    // restored state: after the resume an unresolved frame must start its own
    // bounded audit.
    geometryUnresolvedRounds_ = 0;
    geometryCorrectionFights_ = 0;
    geometryCorrectionPending_ = false;
    geometryRestoreRetryAt_ = 0;
    maximizedSuspended_ = true;
    // The user just took the maximize state over (this ran because the window
    // became maximized while managed). Any "put the maximize back on reveal"
    // intent recorded at stow time is now a stale snapshot: keeping it would
    // re-maximize a window whose frame the user has since chosen themselves.
    stowedFromMaximize_ = false;
    indicator_.Hide();
    pinControl_.Hide();
    Log(L"Managed target %p is maximized or owns its monitor; keeping the session and "
        L"hiding the edge affordance until it returns to a normal frame", target_);
}

bool WindowController::ResumeMaximizedTarget() {
    // The target is back to a normal frame. Re-derive the canonical managed
    // geometry for the current display and put the affordance back; the
    // session, its placement state, and its rescue record stayed live the
    // whole time.
    maximizedSuspended_ = false;
    // Same reason as the suspend half: the user has now declared this window's
    // frame normal, so a "restore the maximize" intent from stow time must not
    // survive into the next explicit give-back.
    stowedFromMaximize_ = false;
    if (IsExpandedPlacement()) {
        // Coming back from a maximize is a reveal for the user, so the watcher
        // gets the same grace period as a fresh reveal. Without this, a dwell
        // timer that expired while the window was maximized collapses the
        // window the instant it is restored.
        expandedWatch_.begin(true, NowSeconds(), kRevealGraceSeconds,
                             static_cast<double>(config_.collapseDwellMs) / 1000.0);
        expandedWatch_.setPinned(pinned_);
    }
    if (RepositionStowed(true)) {
        Log(L"Managed target %p returned to its managed frame after maximize", target_);
        return true;
    }
    // RepositionStowed() owns the bounded retry and the rescue rollback for
    // every failure it can have here; the frame is now an ordinary managed
    // geometry problem again.
    Log(L"Managed target %p could not yet return to its managed frame after maximize; "
        L"retry scheduled", target_);
    return false;
}

void WindowController::CancelMaximizedSuspensionForUserMove() noexcept {
    if (!maximizedSuspended_) return;
    // A drag of a maximized target is Windows restoring it for the user; the
    // pointer's final frame owns the placement decision from here, and the
    // move-size end handler either re-stows or releases the session.
    maximizedSuspended_ = false;
}

std::optional<ledge::core::Edge> WindowController::SnapEdgeForWindow(
    HWND window, HWND ownMessageWindow, HWND indicator, RECT* frame, RECT* workArea) {
    window = TopLevelWindow(window);
    if (!IsUsableTarget(window, ownMessageWindow, indicator)) return std::nullopt;

    RECT current{};
    if (!GetWindowRectChecked(window, current)) return std::nullopt;

    const HMONITOR monitor = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) return std::nullopt;
    if (IsFullscreenFrame(current, info.rcMonitor)) return std::nullopt;

    POINT cursor{current.left + (current.right - current.left) / 2,
                 current.top + (current.bottom - current.top) / 2};
    GetCursorPos(&cursor);
    const auto edge = ledge::core::snapDecision(
        ToCoreRect(current), ToCoreRect(info.rcWork),
        {static_cast<double>(cursor.x), static_cast<double>(cursor.y)});
    if (!edge.has_value()) return std::nullopt;

    // The seam between two monitors is not a user-visible desktop edge. A
    // window crossing that boundary should continue moving freely instead of
    // becoming attached to the wrong display.
    if (IsSharedWorkAreaSeam(monitor, info.rcMonitor, *edge)) return std::nullopt;

    if (frame) *frame = current;
    if (workArea) *workArea = info.rcWork;
    return edge;
}

bool WindowController::IsHoverSuppressed() noexcept {
    QUERY_USER_NOTIFICATION_STATE state = QUNS_NOT_PRESENT;
    if (FAILED(SHQueryUserNotificationState(&state))) return false;
    return state == QUNS_BUSY || state == QUNS_RUNNING_D3D_FULL_SCREEN ||
           state == QUNS_PRESENTATION_MODE;
}

bool WindowController::GetWindowRectChecked(HWND window, RECT& rect) {
    if (!GetWindowRect(window, &rect)) {
        Log(L"GetWindowRect failed for %p: %lu", window, GetLastError());
        return false;
    }
    if (rect.right <= rect.left || rect.bottom <= rect.top) {
        Log(L"Ignoring invalid window RECT for %p", window);
        return false;
    }
    return true;
}

BOOL CALLBACK WindowController::FindFocusCandidateCallback(HWND window, LPARAM parameter) {
    auto& search = *reinterpret_cast<FocusSearch*>(parameter);
    if (window == search.excluded ||
        !IsUsableTarget(window, search.ownMessageWindow, search.indicator)) {
        return TRUE;
    }
    const HWND candidate = TopLevelWindow(window);
    if (candidate == nullptr) return TRUE;

    DWORD processId = 0;
    GetWindowThreadProcessId(candidate, &processId);
    auto& candidates = processId == search.preferredProcessId
        ? search.preferredCandidates : search.candidates;
    if (std::find(candidates.begin(), candidates.end(), candidate) == candidates.end()) {
        candidates.push_back(candidate);
    }
    return TRUE;
}

std::vector<HWND> WindowController::FindFocusCandidates(HWND excluded, HWND ownMessageWindow,
                                                         HWND indicator,
                                                         DWORD preferredProcessId) {
    FocusSearch search{excluded, ownMessageWindow, indicator, preferredProcessId, {}, {}};
    EnumWindows(&WindowController::FindFocusCandidateCallback,
                reinterpret_cast<LPARAM>(&search));
    search.preferredCandidates.insert(search.preferredCandidates.end(),
                                      search.candidates.begin(), search.candidates.end());
    return search.preferredCandidates;
}

bool WindowController::HasValidTarget() const {
    if (!IsStowed() || !target_ || !IsWindow(target_)) return false;
    DWORD processId = 0;
    return GetWindowThreadProcessId(target_, &processId) != 0 &&
           processId == targetProcessId_ &&
           GetPropW(target_, kStowedProperty) == Marker() &&
           GetPropW(target_, kStowedOwnerProperty) == OwnerMarker(GetCurrentProcessId()) &&
           GetPropW(target_, kStowedTokenProperty) == TokenMarker(sessionToken_);
}

bool WindowController::RepairTargetIdentityIfSafe(bool& conflict) {
    conflict = false;
    if (HasValidTarget()) return true;
    if (!IsStowed() || !target_ || !IsWindow(target_) || targetProcessId_ == 0 ||
        targetProcessCreationTime_ == 0 || sessionToken_ == 0) {
        return false;
    }

    DWORD processId = 0;
    const auto processStart = ProcessStartTime(targetProcessId_);
    if (GetWindowThreadProcessId(target_, &processId) == 0 || !processStart.has_value()) {
        return false;
    }
    if (processId != targetProcessId_ || *processStart != targetProcessCreationTime_) {
        conflict = true;
        return false;
    }

    const HANDLE expectedMarker = Marker();
    const HANDLE expectedOwner = OwnerMarker(GetCurrentProcessId());
    const auto ownerStartTime = ProcessStartTime(GetCurrentProcessId());
    if (!ownerStartTime.has_value()) return false;
    const HANDLE expectedOwnerStart = OwnerStartMarker(*ownerStartTime);
    const HANDLE expectedToken = TokenMarker(sessionToken_);
    const HANDLE marker = GetPropW(target_, kStowedProperty);
    const HANDLE owner = GetPropW(target_, kStowedOwnerProperty);
    const HANDLE token = GetPropW(target_, kStowedTokenProperty);
    const bool sessionProofMatches = marker == expectedMarker && token == expectedToken;
    const auto conflicts = [](HANDLE actual, HANDLE expected) noexcept {
        return actual != nullptr && actual != expected;
    };
    if (conflicts(marker, expectedMarker) || conflicts(token, expectedToken) ||
        (!sessionProofMatches && conflicts(owner, expectedOwner))) {
        conflict = true;
        Log(L"Managed target %p identity conflicts with another owner; repair denied", target_);
        return false;
    }

    if (!RestoreStowProperties(target_, expectedMarker, GetCurrentProcessId(), sessionToken_,
                               expectedOwnerStart) || !HasValidTarget()) {
        Log(L"Managed target %p identity repair failed; retaining recovery state", target_);
        return false;
    }
    Log(L"Repaired transient Ledge identity loss for managed target %p", target_);
    return true;
}

void WindowController::RememberAuthoredMove(const RECT& destination) noexcept {
    authoredMoveRect_ = destination;
    authoredMoveUntil_ = GetTickCount64() + kAuthoredMoveEventGraceMs;
}

bool WindowController::IsMatchingAuthoredMove(bool isMouseDrag) const noexcept {
    if (isMouseDrag || authoredMoveUntil_ == 0 ||
        GetTickCount64() > authoredMoveUntil_ || !target_) {
        return false;
    }
    RECT actual{};
    return GetWindowRectChecked(target_, actual) && MatchesRect(actual, authoredMoveRect_);
}

ULONG_PTR WindowController::DestroyEventToken(HWND window) const noexcept {
    if (!window || window != target_) return 0;
    const HANDLE token = GetPropW(window, kStowedTokenProperty);
    return token ? reinterpret_cast<ULONG_PTR>(token) : sessionToken_;
}

ULONG_PTR WindowController::EventToken(HWND window) const noexcept {
    if (!window || window != target_ || !IsStowed() || sessionToken_ == 0) return 0;
    return sessionToken_;
}

bool WindowController::MatchesEventToken(HWND window, ULONG_PTR eventToken) const noexcept {
    if (!window || window != target_ || !IsStowed() || eventToken == 0 ||
        eventToken != sessionToken_) {
        return false;
    }
    const HANDLE marker = GetPropW(window, kStowedTokenProperty);
    return marker == TokenMarker(sessionToken_);
}

}  // namespace ledge::native

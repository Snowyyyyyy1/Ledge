"""Fault-injection tests for the actual controller release methods, without an HWND.

Run directly with Python 3 and a C++20 compiler (CXX, default c++). The test
extracts production method bodies instead of duplicating the recovery policy.
This is not a Windows integration test. Main must register it with CTest.
"""

import os
import re
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest
from controller_source import controller_source


INDICATOR_SOURCE = Path(__file__).resolve().parents[1] / "EdgeIndicator.cpp"
APP_SOURCE = Path(__file__).resolve().parents[1] / "App.cpp"
COORDINATOR_SOURCE = Path(__file__).resolve().parents[1] / "WindowCoordinator.cpp"


def method(source, name):
    signature = f"WindowController::{name}("
    start = source.rfind("\n", 0, source.index(signature)) + 1
    # These methods are top-level definitions; their closing braces are the
    # only unindented closing braces before the following method.
    end = source.index("\n}", start) + 2
    return source[start:end]


def compile_and_run(program):
    with tempfile.TemporaryDirectory(prefix="ledge-controller-contract-") as directory:
        cpp = Path(directory) / "contract.cpp"
        executable = Path(directory) / ("contract.exe" if os.name == "nt" else "contract")
        cpp.write_text(program, encoding="utf-8")
        compiler = shlex.split(os.environ.get("CXX", "c++"))
        subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                   str(cpp), "-o", str(executable)], check=True)
        return subprocess.run([str(executable)], check=False).returncode


HARNESS = r"""
#include <cstdio>
#include <string>
using HWND = int;
using HANDLE = void*;
using ULONGLONG = unsigned long long;
using UINT = unsigned int;
struct RECT { long left, top, right, bottom; };
constexpr UINT USER_DEFAULT_SCREEN_DPI = 96;
constexpr wchar_t kStowedOwnerStartProperty[] = L"owner";
[[maybe_unused]] constexpr ULONGLONG kGeometryRestoreRetryDelayMs = 1000;
constexpr int kMaxMinimizedPlacementRetries = 3;
struct Surface {
    bool visible = true;
    void Hide() { visible = false; }
    void SetPinned(bool) {}
};
struct Watch { void reset() {} };
struct Window {
    bool valid = true, visible = true, iconic = false, readable = true;
    RECT frame{3000, 0, 3600, 500};
} window;
bool IsWindowVisible(HWND) { return window.visible; }
bool IsIconic(HWND) { return window.iconic; }
bool GetWindowRectChecked(HWND, RECT& rect) {
    rect = window.frame;
    return window.readable;
}
bool MatchesRect(const RECT& a, const RECT& b) {
    return a.left == b.left && a.top == b.top &&
           a.right == b.right && a.bottom == b.bottom;
}
bool IsReachableOnAnyMonitor(const RECT& r) {
    return r.left >= 0 && r.top >= 0 && r.right <= 1920 && r.bottom <= 1080;
}
ULONGLONG GetTickCount64() { return 100; }
unsigned long GetCurrentProcessId() { return 7; }
HANDLE GetPropW(HWND, const wchar_t*) { return nullptr; }
template<class... Args> void Log(const wchar_t*, Args...) {}
class WindowController {
public:
    HWND target_ = 1;
    int targetProcessId_ = 7, sessionToken_ = 9;
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::stowed;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    bool pinned_ = false;
    bool hoverPending_ = false, indicatorRecoveryPending_ = true;
    bool rescueCleanupPending_ = false, rescueRollbackPending_ = false;
    bool rescueRollbackRemovalPending_ = false;
    bool record = true, markers = true;
    bool removeMarkersSucceeds = true, removeRecordSucceeds = true;
    bool restoreSucceeds = false, restoreReleasesWithCleanupPending = false;
    bool minimizedPlacementRetryPending_ = true, placementSucceeds = false;
    RECT minimizedPlacementRetryDestination_{}, minimizedPlacementRetryBasis_{};
    RECT expandedRect_{};
    UINT targetDpi_ = USER_DEFAULT_SCREEN_DPI;
    int minimizedPlacementRetryCount_ = 2;
    ULONGLONG minimizedPlacementRetryAt_ = 0;
    ULONGLONG hoverStartedAt_ = 0, indicatorRetryAt_ = 0;
    ULONGLONG geometryRestoreRetryAt_ = 0;
    Surface indicator_, pinControl_;
    Watch expandedWatch_;
    void CancelAnimation() {}
    bool HasValidTarget() { return window.valid; }
    HANDLE Marker() { return nullptr; }
    bool RemoveStowProperties(HWND) {
        if (!removeMarkersSucceeds) return false;
        markers = false;
        return true;
    }
    bool RestoreStowProperties(HWND, HANDLE, int, int, HANDLE) {
        markers = true;
        return true;
    }
    bool RemoveCurrentRescue() {
        if (!removeRecordSucceeds) return false;
        record = false;
        return true;
    }
    void ClearStowedState(bool forget = false) {
        placement_ = Placement::floating;
        if (forget) { record = false; markers = false; }
    }
    bool Restore(bool) {
        if (restoreSucceeds) ClearStowedState(true);
        if (restoreReleasesWithCleanupPending) {
            rescueCleanupPending_ = true;
            ClearStowedState(false);
        }
        return restoreSucceeds;
    }
    bool MoveMinimizedPlacement(const RECT&, const RECT&, const wchar_t*) {
        return placementSucceeds;
    }
    void ScheduleMinimizedPlacementRetry(const RECT&, const RECT&) {}
    void RetryMinimizedPlacementIfNeeded();
    bool RetryPendingRescueRollback() {
        return !rescueRollbackPending_ && !rescueRollbackRemovalPending_;
    }
    void RetryIndicatorIfNeeded() {}
    void EnterGeometryRecovery(const RECT&, unsigned) {
        geometryRestoreRetryAt_ = GetTickCount64() + kGeometryRestoreRetryDelayMs;
        indicatorRecoveryPending_ = true;
        indicatorRetryAt_ = GetTickCount64();
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        pinControl_.Hide();
    }
    bool ReleaseInPlace(const RECT&);
    bool ReleaseAfterGeometryFailure(const RECT&);
};
"""


CASES = r"""
int main(int argc, char** argv) {
    if (argc != 2) return 2;
    const std::string scenario = argv[1];
    WindowController c;
    const RECT reachable{100, 100, 700, 600};
    RECT observed = window.frame;
    bool expectRelease = false, expectCleanup = false;
    bool inPlace = false;
    bool minimizedRetry = false;
    if (scenario == "offscreen") {}
    else if (scenario == "hidden") { window.frame = reachable; window.visible = false; }
    else if (scenario == "iconic") { window.frame = reachable; window.iconic = true; }
    else if (scenario == "unreadable") { window.readable = false; }
    else if (scenario == "identity_changed") { window.frame = reachable; window.valid = false; }
    else if (scenario == "safe_current_frame") { window.frame = reachable; expectRelease = true; }
    else if (scenario == "restore_success") { c.restoreSucceeds = true; expectRelease = true; }
    else if (scenario == "restore_cleanup_pending") {
        c.restoreReleasesWithCleanupPending = true; expectCleanup = true;
    }
    else if (scenario == "marker_cleanup_failure") {
        window.frame = reachable; c.removeMarkersSucceeds = false; expectCleanup = true;
    }
    else if (scenario == "record_cleanup_failure") {
        window.frame = reachable; c.removeRecordSucceeds = false; expectCleanup = true;
    }
    else if (scenario == "drag_stale_frame") { observed = reachable; inPlace = true; }
    else if (scenario == "drag_hidden") {
        observed = window.frame = reachable; window.visible = false; inPlace = true;
    }
    else if (scenario == "drag_iconic") {
        observed = window.frame = reachable; window.iconic = true; inPlace = true;
    }
    else if (scenario == "drag_reachable") {
        observed = window.frame = reachable; inPlace = true; expectRelease = true;
    }
    else if (scenario == "minimized_retry_exhausted") {
        window.iconic = true; minimizedRetry = true;
    }
    else if (scenario == "minimized_retry_success") {
        window.iconic = true; minimizedRetry = true;
        c.placementSucceeds = true; expectRelease = true;
    }
    else return 2;
    bool result;
    if (minimizedRetry) {
        c.RetryMinimizedPlacementIfNeeded();
        result = !c.IsStowed() && !c.record;
    } else {
        result = inPlace ? c.ReleaseInPlace(observed)
                         : c.ReleaseAfterGeometryFailure(observed);
    }
    bool safe = expectRelease
        ? result && !c.IsStowed() && !c.record && !c.markers
        : expectCleanup
            ? !result && !c.IsStowed() && c.record && c.markers && c.rescueCleanupPending_
            : !result && c.IsStowed() && c.record && c.markers && !c.rescueCleanupPending_;
    if (!expectRelease && !expectCleanup && !inPlace) {
        safe = safe && c.geometryRestoreRetryAt_ > GetTickCount64();
        if (!minimizedRetry) {
            // Geometry recovery must leave a live edge handle; otherwise a
            // failed restore strands the managed window without a user path.
            safe = safe && c.indicator_.visible && !c.pinControl_.visible;
        }
    }
    if (!safe) {
        std::fprintf(stderr, "%s: result=%d stowed=%d record=%d markers=%d cleanup=%d\n",
            argv[1], result, c.IsStowed(), c.record, c.markers, c.rescueCleanupPending_);
        return 1;
    }
    return 0;
}
"""


class RecoveryTests(unittest.TestCase):
    def test_activity_hooks_are_bounded_and_marshaled_to_app_thread(self):
        """Menu/dialog/capture hooks wake reconciliation without global object scans."""
        source = APP_SOURCE.read_text(encoding="utf-8")
        header = (APP_SOURCE.parent / "App.h").read_text(encoding="utf-8")
        initialize = source[source.index("constexpr DWORD hookFlags"):
                            source.index("RememberUsableForeground",
                                         source.index("constexpr DWORD hookFlags"))]
        callback = source[source.index("void CALLBACK App::WinEventProc"):]
        handler = source[source.index("case kApplicationActivityRefreshMessage"):
                         source.index("case kForegroundChangedMessage")]

        self.assertIn("EVENT_SYSTEM_MENUSTART", initialize)
        self.assertIn("EVENT_SYSTEM_MENUPOPUPEND", initialize)
        self.assertIn("EVENT_SYSTEM_DIALOGSTART", initialize)
        self.assertIn("EVENT_SYSTEM_DIALOGEND", initialize)
        self.assertIn("EVENT_SYSTEM_CAPTURESTART", initialize)
        self.assertIn("EVENT_SYSTEM_CAPTUREEND", initialize)
        self.assertNotIn("EVENT_OBJECT_SHOW", initialize)
        self.assertNotIn("EVENT_OBJECT_HIDE", initialize)
        self.assertIn("QueueApplicationActivityRefresh()", callback)
        self.assertIn("InterlockedCompareExchange", source)
        self.assertIn("PostMessageW(messageWindow_, kApplicationActivityRefreshMessage", source)
        self.assertIn("windows_.Tick();", handler)
        self.assertIn("menuLifecycleHook_", header)
        self.assertIn("dialogLifecycleHook_", header)
        self.assertIn("captureLifecycleHook_", header)

    def test_transient_popup_ownership_is_target_scoped(self):
        """Menus keep the managed app active without becoming new targets."""
        source = controller_source()
        helper = method(source, "IsTransientPopupOwnedByTarget")
        managed = method(source, "IsManagedTransientForeground")
        tick = method(source, "Tick")
        self.assertIn("SampleAppActivity", tick)
        self.assertIn("ExpandedWatchActivity", source)
        self.assertIn("IsManagedTransientForeground", source)
        self.assertNotIn("const bool appActive = GetForegroundWindow() == target_;", tick)
        self.assertIn("IsTargetRelatedTransientWindow", source)
        self.assertIn("kTransientPopupGraceMs", source)
        self.assertIn("IsPopupLikeWindow", source)
        self.assertIn("IsTargetProcessWindow", method(source, "SampleAppActivity"))
        self.assertIn("transientForegroundUntil_", method(source, "SampleAppActivity"))
        self.assertIn("ExpandedWatchActivity::unknown", method(source, "SampleAppActivity"))
        self.assertIn("GA_ROOTOWNER", helper)
        self.assertIn("WS_POPUP", helper)
        self.assertIn("GUI_INMENUMODE | GUI_POPUPMENUMODE", helper)
        self.assertIn("GUI_SYSTEMMENUMODE", helper)
        self.assertIn("hwndMenuOwner", helper)
        self.assertIn("hwndCapture", helper)
        self.assertIn("GetWindowThreadProcessId", helper)
        self.assertIn("ClassIs(window, L\"#32768\")", source)
        self.assertNotIn('if (ClassIs(popup, L\"#32768\")) return true;', helper)
        collapse_failure = method(source, "HandleAnimationFailure")
        self.assertIn("IsReachableOnAnyMonitor(actual)", collapse_failure)
        audit = method(source, "AuditStowedGeometry")
        self.assertIn("EnterGeometryRecovery(info.rcWork", audit)
        self.assertNotIn("indicator_.Hide();\n    pinControl_.Hide();", audit[audit.rfind("const bool corrected"):])

        program = r"""
#include <cstddef>
#include <cstdint>
#include <cwchar>
using BOOL = int;
using DWORD = unsigned long;
using HWND = void*;
using LONG_PTR = long long;
constexpr BOOL TRUE = 1;
constexpr LONG_PTR WS_CHILD = static_cast<LONG_PTR>(0x40000000u);
constexpr LONG_PTR WS_POPUP = static_cast<LONG_PTR>(0x80000000u);
constexpr LONG_PTR WS_EX_TOOLWINDOW = static_cast<LONG_PTR>(0x00000080u);
constexpr LONG_PTR WS_EX_NOACTIVATE = static_cast<LONG_PTR>(0x08000000u);
constexpr unsigned GA_ROOT = 2;
[[maybe_unused]] constexpr unsigned GA_ROOTOWNER = 3;
constexpr DWORD GUI_INMENUMODE = 0x00000004u;
constexpr DWORD GUI_SYSTEMMENUMODE = 0x00000008u;
constexpr DWORD GUI_POPUPMENUMODE = 0x00000010u;
constexpr int GWL_STYLE = -16;
constexpr int GWL_EXSTYLE = -20;

struct FakeWindow {
    bool valid = false;
    bool visible = false;
    bool iconic = false;
    LONG_PTR style = 0;
    DWORD processId = 0;
    DWORD threadId = 0;
    HWND owner = nullptr;
    const wchar_t* className = L"";
    LONG_PTR exStyle = 0;
};

struct FakeGuiInfo {
    bool valid = false;
    DWORD flags = 0;
    HWND hwndCapture = nullptr;
    HWND hwndMenuOwner = nullptr;
};

struct RECT { long left, top, right, bottom; };
struct GUITHREADINFO {
    DWORD cbSize = 0;
    DWORD flags = 0;
    HWND hwndActive = nullptr;
    HWND hwndFocus = nullptr;
    HWND hwndCapture = nullptr;
    HWND hwndMenuOwner = nullptr;
    HWND hwndMoveSize = nullptr;
    HWND hwndCaret = nullptr;
    RECT rcCaret{};
};

FakeWindow windows[16];
FakeGuiInfo guiInfo[32];

std::size_t Index(HWND window) {
    return static_cast<std::size_t>(reinterpret_cast<std::uintptr_t>(window));
}

FakeWindow& Window(HWND window) { return windows[Index(window)]; }

BOOL IsWindow(HWND window) { return window && Window(window).valid ? TRUE : 0; }
BOOL IsWindowVisible(HWND window) { return window && Window(window).visible ? TRUE : 0; }
BOOL IsIconic(HWND window) { return window && Window(window).iconic ? TRUE : 0; }
LONG_PTR GetWindowLongPtrW(HWND window, int index) {
    return index == GWL_EXSTYLE ? Window(window).exStyle : Window(window).style;
}
DWORD GetWindowThreadProcessId(HWND window, DWORD* processId) {
    if (!window) return 0;
    if (processId) *processId = Window(window).processId;
    return Window(window).threadId;
}
HWND GetAncestor(HWND window, unsigned) {
    if (!window) return nullptr;
    HWND current = window;
    for (int depth = 0; depth != 16; ++depth) {
        const HWND owner = Window(current).owner;
        if (!owner) return current;
        current = owner;
    }
    return nullptr;
}
BOOL GetGUIThreadInfo(DWORD threadId, GUITHREADINFO* info) {
    if (!info || threadId >= 32 || !guiInfo[threadId].valid) return 0;
    info->cbSize = sizeof(GUITHREADINFO);
    info->flags = guiInfo[threadId].flags;
    info->hwndCapture = guiInfo[threadId].hwndCapture;
    info->hwndMenuOwner = guiInfo[threadId].hwndMenuOwner;
    return TRUE;
}
BOOL ClassIs(HWND window, const wchar_t* expected) {
    return window && expected && std::wcscmp(Window(window).className, expected) == 0;
}

class Surface {
public:
    HWND window = nullptr;
    HWND hwnd() const { return window; }
};

class WindowController {
public:
    HWND target_ = nullptr;
    HWND ownMessageWindow_ = nullptr;
    Surface indicator_, pinControl_;
    static bool IsTransientPopupOwnedByTarget(HWND popup, HWND target) noexcept;
    bool IsManagedTransientForeground(HWND window) const noexcept;
};

""" + helper + "\n" + managed + r"""

HWND Handle(std::uintptr_t value) {
    return reinterpret_cast<HWND>(value);
}

bool LogicalAppActive(const WindowController& controller, HWND foreground) {
    return foreground == controller.target_ ||
           controller.IsManagedTransientForeground(foreground);
}

int main() {
    const HWND target = Handle(1);
    const HWND contextMenu = Handle(2);
    const HWND emojiSubmenu = Handle(3);
    const HWND persistentToolWindow = Handle(4);
    const HWND otherAppPopup = Handle(5);
    const HWND unownedPopup = Handle(6);
    const HWND destroyedPopup = Handle(7);
    const HWND childWindow = Handle(8);
    const HWND normalOwnedWindow = Handle(9);
    const HWND messageWindow = Handle(10);
    const HWND indicatorWindow = Handle(11);
    const HWND pinWindow = Handle(12);
    const HWND otherTarget = Handle(13);

    windows[1] = {true, true, false, 0, 42, 11, nullptr, L"WeChatMain"};
    // Standard menus often have no useful owner chain; their GUI-thread
    // menu-owner/capture state is the target-scoping evidence.
    windows[2] = {true, true, false, WS_POPUP, 42, 12, nullptr, L"#32768"};
    windows[3] = {true, true, false, WS_POPUP, 42, 11, contextMenu, L"WeChatEmojiPopup"};
    windows[4] = {true, true, false, WS_POPUP, 42, 13, target, L"WeChatToolPane"};
    windows[5] = {true, true, false, WS_POPUP, 99, 20, target, L"OtherAppPopup"};
    windows[6] = {true, true, false, WS_POPUP, 42, 13, nullptr, L"UnownedPopup"};
    windows[7] = {false, true, false, WS_POPUP, 42, 11, target, L"DestroyedPopup"};
    windows[8] = {true, true, false, WS_CHILD | WS_POPUP, 42, 11, target, L"ChildWindow"};
    windows[9] = {true, true, false, 0, 42, 13, target, L"NormalOwnedWindow"};
    windows[10] = {true, true, false, WS_POPUP, 42, 13, nullptr, L"LedgeMessage"};
    windows[11] = {true, true, false, WS_POPUP, 42, 13, nullptr, L"LedgeIndicator"};
    windows[12] = {true, true, false, WS_POPUP, 42, 13, nullptr, L"LedgePin"};
    windows[13] = {true, true, false, 0, 42, 13, nullptr, L"OtherTarget"};

    // The submenu uses a real nested owner chain and custom class. Its GUI
    // thread reports popup-menu mode and pointer capture.
    guiInfo[11] = {true, GUI_POPUPMENUMODE, emojiSubmenu, target};
    // Force the strict predicate to use the target GUI thread (11) for the
    // standard-menu candidate whose popup thread (12) has no snapshot.
    guiInfo[12] = {};

    WindowController controller;
    controller.target_ = target;
    controller.ownMessageWindow_ = messageWindow;
    controller.indicator_.window = indicatorWindow;
    controller.pinControl_.window = pinWindow;

    if (!LogicalAppActive(controller, target)) return 1;
    if (!LogicalAppActive(controller, contextMenu)) return 2;
    if (!LogicalAppActive(controller, emojiSubmenu)) return 3;
    if (LogicalAppActive(controller, persistentToolWindow)) return 4;
    if (LogicalAppActive(controller, otherAppPopup)) return 5;
    if (LogicalAppActive(controller, unownedPopup)) return 6;
    if (LogicalAppActive(controller, destroyedPopup)) return 7;
    if (!LogicalAppActive(controller, childWindow)) return 8;
    if (LogicalAppActive(controller, normalOwnedWindow)) return 9;
    if (LogicalAppActive(controller, messageWindow)) return 10;
    if (LogicalAppActive(controller, indicatorWindow)) return 11;
    if (LogicalAppActive(controller, pinWindow)) return 12;
    if (WindowController::IsTransientPopupOwnedByTarget(emojiSubmenu, otherTarget)) return 13;
    return 0;
}
"""
        self.assertEqual(0, compile_and_run(program))

    def test_popup_activity_fails_open_until_pointer_leaves(self):
        """Popup-shaped surfaces stay safe, while unrelated windows eventually expire."""
        source = controller_source()
        popup = method(source, "IsPopupLikeWindow").replace(
            "WindowController::IsPopupLikeWindow", "IsPopupLikeWindow")
        cursor = method(source, "IsCursorOverWindow").replace(
            "WindowController::IsCursorOverWindow", "IsCursorOverWindow")
        process = method(source, "IsTargetProcessWindow").replace(
            "WindowController::IsTargetProcessWindow", "IsTargetProcessWindow")
        shell = method(source, "IsShellSurface").replace(
            "WindowController::IsShellSurface", "IsShellSurface")
        sample = method(source, "SampleAppActivity").replace(
            "WindowController::SampleAppActivity", "SampleAppActivity")
        program = r"""
#include <cstdint>
#include <cwchar>
using BOOL = int;
using DWORD = unsigned long;
using HWND = void*;
using LONG_PTR = long long;
using ULONGLONG = unsigned long long;
struct POINT { long x, y; };
struct RECT { long left, top, right, bottom; };
constexpr BOOL TRUE = 1;
constexpr BOOL FALSE = 0;
constexpr LONG_PTR WS_CHILD = static_cast<LONG_PTR>(0x40000000u);
constexpr LONG_PTR WS_POPUP = static_cast<LONG_PTR>(0x80000000u);
constexpr LONG_PTR WS_EX_TOOLWINDOW = static_cast<LONG_PTR>(0x00000080u);
constexpr LONG_PTR WS_EX_NOACTIVATE = static_cast<LONG_PTR>(0x08000000u);
constexpr int GWL_STYLE = -16;
constexpr int GWL_EXSTYLE = -20;
constexpr ULONGLONG kTransientPopupGraceMs = 1000;
[[maybe_unused]] constexpr unsigned GA_ROOTOWNER = 3;

struct FakeWindow {
    bool valid = false;
    LONG_PTR style = 0;
    LONG_PTR exStyle = 0;
    DWORD processId = 0;
    HWND owner = nullptr;
    RECT frame{};
    const wchar_t* className = L"";
};
FakeWindow windows[12];
FakeWindow& Window(HWND window) {
    return windows[static_cast<std::uintptr_t>(reinterpret_cast<std::uintptr_t>(window))];
}
BOOL IsWindow(HWND window) { return window && Window(window).valid ? TRUE : 0; }
LONG_PTR GetWindowLongPtrW(HWND window, int index) {
    if (index == GWL_EXSTYLE) return Window(window).exStyle;
    return Window(window).style;
}
DWORD GetWindowThreadProcessId(HWND window, DWORD* processId) {
    if (!window) return 0;
    if (processId) *processId = Window(window).processId;
    return Window(window).processId + 100;
}
BOOL ClassIs(HWND window, const wchar_t* expected) {
    return window && expected && std::wcscmp(Window(window).className, expected) == 0;
}
BOOL GetWindowRect(HWND window, RECT* rect) {
    if (!window || !rect || !IsWindow(window)) return 0;
    *rect = Window(window).frame;
    return TRUE;
}
HWND GetAncestor(HWND window, unsigned) {
    // Root owner: walk the fake owner chain to its last link.
    HWND root = window;
    while (root && Window(root).owner) root = Window(root).owner;
    return root;
}
BOOL PtInRect(const RECT* rect, POINT point) {
    return rect && point.x >= rect->left && point.x < rect->right &&
           point.y >= rect->top && point.y < rect->bottom;
}
namespace ledge { namespace core {
enum class ExpandedWatchActivity { inactive, active, transient, unknown };
}}
struct Surface {
    HWND window = nullptr;
    HWND hwnd() const { return window; }
};
class WindowController {
public:
    HWND target_ = nullptr;
    DWORD targetProcessId_ = 42;
    HWND ownMessageWindow_ = nullptr;
    Surface indicator_, pinControl_;
    HWND transientForeground_ = nullptr;
    ULONGLONG transientForegroundUntil_ = 0;
    bool IsManagedTransientForeground(HWND) const noexcept { return false; }
    bool IsTargetRelatedTransientWindow(HWND, HWND) noexcept { return false; }
    bool IsLedgeOwnedWindow(HWND) noexcept { return false; }
""" + popup + shell + cursor + process + sample + r"""
};

HWND Handle(std::uintptr_t value) {
    return reinterpret_cast<HWND>(value);
}
int main() {
    const HWND target = Handle(1);
    const HWND sameProcessPopup = Handle(2);
    const HWND helperPopup = Handle(3);
    const HWND unrelatedPopup = Handle(4);
    const HWND customOwnedPopup = Handle(5);
    const HWND sameProcessTopLevel = Handle(6);
    const HWND unrelatedTopLevel = Handle(7);
    windows[1] = {true, 0, 0, 42, nullptr,
                  {100, 100, 800, 700}, L"WeChatMain"};
    // Standard popup form, same process as WeChat.
    windows[2] = {true, WS_POPUP, 0, 42, target,
                  {100, 100, 500, 400}, L"WeChatEmoji"};
    // Helper-process popup with tool/no-activate styles. It has no GUI-owner
    // evidence in this fixture, so SampleAppActivity must use the bounded
    // pointer/safety-rectangle fallback rather than treating it as inactive.
    windows[3] = {true, WS_POPUP, WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, 99, target,
                  {100, 100, 500, 400}, L"WeChat朋友圈提示"};
    // An unrelated popup may enter the same fail-open fallback, but it must
    // become inactive after the pointer leaves and its bounded grace expires.
    windows[4] = {true, WS_POPUP, WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, 77, nullptr,
                  {900, 100, 1100, 300}, L"UnrelatedToolWindow"};
    // A custom top-level owner-directed surface is intentionally not WS_POPUP;
    // process-level app activity must still keep it active for same-process
    // WeChat confirmation/delete affordances.
    windows[5] = {true, 0, WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, 42, target,
                  {120, 120, 480, 360}, L"WeChatDeleteConfirmation"};
    // Application activity is process-scoped. A same-process top-level surface
    // keeps the app active even before Windows publishes popup/owner metadata.
    windows[6] = {true, 0, 0, 42, nullptr,
                  {140, 140, 700, 500}, L"WeChatMomentsNotice"};
    windows[7] = {true, 0, 0, 77, nullptr,
                  {900, 100, 1300, 500}, L"OtherApplication"};
    // Edge download bubble: same process, WS_POPUP | WS_EX_TOOLWINDOW, partly
    // outside the target frame.
    windows[8] = {true, WS_POPUP, WS_EX_TOOLWINDOW, 42, nullptr,
                  {600, 300, 1000, 900}, L"Chrome_WidgetWin_1"};
    // A second Edge main window in the same browser process.
    windows[9] = {true, 0, 0, 42, nullptr,
                  {1200, 100, 1800, 700}, L"Chrome_WidgetWin_1"};
    // The desktop is WS_POPUP and covers the monitor.
    windows[10] = {true, WS_POPUP, WS_EX_TOOLWINDOW, 55, nullptr,
                   {0, 0, 1920, 1080}, L"Progman"};

    WindowController controller;
    controller.target_ = target;
    const POINT insideTarget{200, 200};
    const POINT insideUnrelatedPopup{950, 150};
    const POINT outside{10, 10};

    if (controller.SampleAppActivity(target, insideTarget, true, 100) !=
        ledge::core::ExpandedWatchActivity::active) return 1;
    if (controller.SampleAppActivity(sameProcessPopup, insideTarget, true, 110) !=
        ledge::core::ExpandedWatchActivity::transient) return 2;
    if (controller.SampleAppActivity(customOwnedPopup, insideTarget, true, 120) !=
        ledge::core::ExpandedWatchActivity::transient) return 3;
    // Pointer away from every target surface: the app is active, not in a
    // transient, so the watcher's outside dwell can collapse the window.
    if (controller.SampleAppActivity(sameProcessTopLevel, outside, false, 130) !=
        ledge::core::ExpandedWatchActivity::active) return 4;
    if (controller.SampleAppActivity(sameProcessTopLevel, insideTarget, true, 131) !=
        ledge::core::ExpandedWatchActivity::transient) return 17;

    // Keep the helper popup open well beyond one grace interval while the
    // pointer remains in the target safety rectangle. It must never collapse.
    if (controller.SampleAppActivity(helperPopup, insideTarget, true, 200) !=
        ledge::core::ExpandedWatchActivity::transient) return 5;
    if (controller.SampleAppActivity(helperPopup, insideTarget, true, 1500) !=
        ledge::core::ExpandedWatchActivity::transient) return 6;
    if (controller.SampleAppActivity(helperPopup, insideTarget, true, 5000) !=
        ledge::core::ExpandedWatchActivity::transient) return 7;
    if (controller.transientForegroundUntil_ <= 5000) return 8;

    // Leaving both surfaces starts the bounded expiry; after it expires the
    // helper popup is allowed to become inactive.
    if (controller.SampleAppActivity(helperPopup, outside, false, 6000) !=
        ledge::core::ExpandedWatchActivity::unknown) return 9;
    if (controller.SampleAppActivity(helperPopup, outside, false, 6001) !=
        ledge::core::ExpandedWatchActivity::inactive) return 10;

    // The unrelated tool popup also gets only bounded protection: pointer on
    // it is safe, but moving away must not leave the watcher fail-open forever.
    if (controller.SampleAppActivity(unrelatedPopup, insideUnrelatedPopup, false, 7000) !=
        ledge::core::ExpandedWatchActivity::transient) return 11;
    if (controller.SampleAppActivity(unrelatedPopup, outside, false, 8000) !=
        ledge::core::ExpandedWatchActivity::unknown) return 12;
    if (controller.SampleAppActivity(unrelatedPopup, outside, false, 8001) !=
        ledge::core::ExpandedWatchActivity::inactive) return 13;
    if (controller.SampleAppActivity(unrelatedPopup, outside, false, 9000) !=
        ledge::core::ExpandedWatchActivity::inactive) return 14;

    // A normal top-level window from another application must not inherit or
    // renew popup grace after the transient lease has expired.
    if (controller.SampleAppActivity(unrelatedTopLevel, outside, false, 10000) !=
        ledge::core::ExpandedWatchActivity::inactive) return 15;
    if (controller.transientForeground_ || controller.transientForegroundUntil_ != 0) return 16;

    // Edge download bubble holds foreground. Pointer on it keeps the window;
    // pointer away lets it collapse instead of holding it forever.
    const HWND downloadBubble = Handle(8);
    const POINT onBubbleOutsideTarget{900, 800};
    if (controller.SampleAppActivity(downloadBubble, onBubbleOutsideTarget, false, 11000) !=
        ledge::core::ExpandedWatchActivity::transient) return 18;
    if (controller.SampleAppActivity(downloadBubble, outside, false, 11100) !=
        ledge::core::ExpandedWatchActivity::active) return 19;
    // The pointer on another main window of the same process is not on a
    // target surface.
    const HWND otherMainWindow = Handle(9);
    const POINT onOtherMainWindow{1500, 400};
    if (controller.SampleAppActivity(otherMainWindow, onOtherMainWindow, false, 12000) !=
        ledge::core::ExpandedWatchActivity::active) return 20;
    // The desktop never counts as a popup, although the pointer is always on it.
    const HWND desktop = Handle(10);
    if (controller.SampleAppActivity(desktop, onOtherMainWindow, false, 13000) !=
        ledge::core::ExpandedWatchActivity::inactive) return 21;
    return 0;
}
"""
        self.assertEqual(0, compile_and_run(program))

    def test_rescue_rollback_retry_requires_identity_and_retries_storage(self):
        """Payload and removal rollback retry without becoming session cleanup."""
        source = controller_source()
        retry = method(source, "RetryPendingRescueRollback").replace(
            "WindowController::RetryPendingRescueRollback", "RetryPendingRescueRollback")
        program = r"""
#include <cstdint>
#include <cwchar>
#include <optional>
#include <string>
#include <utility>
using BOOL = int;
using DWORD = unsigned long;
using HANDLE = void*;
using HWND = void*;
using ULONG_PTR = std::uintptr_t;
using ULONGLONG = unsigned long long;
constexpr wchar_t kStowedProperty[] = L"stowed";
constexpr wchar_t kStowedOwnerProperty[] = L"owner";
constexpr wchar_t kStowedTokenProperty[] = L"token";
constexpr ULONGLONG kRescueRollbackRetryDelayMs = 1000;

namespace ledge::core {
struct Point { double x = 0.0, y = 0.0; };
struct Size { double width = 0.0, height = 0.0; };
struct Rect { Point origin{}; Size size{}; };
struct RescueRecord {
    std::uint64_t windowHandle = 0;
    std::uint32_t processId = 0;
    std::uint64_t processCreationTime = 0;
    std::string imagePath;
    Rect visibleFrame{};
    Point safeRestoreOrigin{};
    Rect displayFrame{};
    Rect workFrame{};
    Rect stowedFrame{};
    std::uint32_t dpi = 0;
    std::int64_t updatedAt = 0;
};
}

enum class RescueIdentityStatus { match, mismatch, unavailable };
bool windowValid = true;
bool markerValid = true;
bool ownerValid = true;
bool tokenValid = true;
RescueIdentityStatus identityStatus = RescueIdentityStatus::match;
ULONGLONG tickNow = 0;
std::int64_t unixNow = 900;
int upsertCalls = 0;
bool upsertSucceeds = false;
int removeCalls = 0;
bool removeSucceeds = false;

bool IsWindow(HWND window) { return window && windowValid; }
HANDLE Marker() {
    static int marker = 0;
    return &marker;
}
HANDLE OwnerMarker(DWORD processId) {
    return reinterpret_cast<HANDLE>(static_cast<ULONG_PTR>(processId));
}
HANDLE TokenMarker(ULONG_PTR token) {
    return reinterpret_cast<HANDLE>(token);
}
HANDLE GetPropW(HWND, const wchar_t* name) {
    if (std::wcscmp(name, kStowedProperty) == 0) return markerValid ? Marker() : nullptr;
    if (std::wcscmp(name, kStowedOwnerProperty) == 0) {
        return ownerValid ? OwnerMarker(42) : nullptr;
    }
    if (std::wcscmp(name, kStowedTokenProperty) == 0) {
        return tokenValid ? TokenMarker(9) : nullptr;
    }
    return nullptr;
}
RescueIdentityStatus CheckRescueIdentity(
    HWND, const ledge::core::RescueRecord&) {
    return identityStatus;
}
ULONGLONG GetTickCount64() { return tickNow; }
DWORD GetCurrentProcessId() { return 42; }
std::int64_t UnixNow() { return unixNow; }
template<class... Args> void Log(const wchar_t*, Args...) {}

struct RescueStore {
    bool upsert(ledge::core::RescueRecord, std::int64_t) {
        ++upsertCalls;
        return upsertSucceeds;
    }
};
class WindowController {
public:
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::stowed;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    bool rescueCleanupPending_ = false;
    HWND target_ = reinterpret_cast<HWND>(1);
    DWORD targetProcessId_ = 42;
    ULONGLONG targetProcessCreationTime_ = 77;
    std::string targetImagePath_ = "wechat.exe";
    ULONG_PTR sessionToken_ = 9;
    std::optional<ledge::core::RescueRecord> rescueRecord_;
    std::optional<ledge::core::RescueRecord> rescueRollbackPending_;
    bool rescueRollbackRemovalPending_ = false;
    std::optional<ledge::core::RescueRecord> rescueRollbackRemovalExpected_;
    ULONGLONG rescueRollbackRetryAt_ = 0;
    RescueStore rescueStore_;
    bool RemoveCurrentRescue() {
        ++removeCalls;
        if (!removeSucceeds) return false;
        rescueRecord_.reset();
        return true;
    }
""" + retry + r"""
};

ledge::core::RescueRecord Record() {
    ledge::core::RescueRecord record;
    record.windowHandle = 1;
    record.processId = 42;
    record.processCreationTime = 77;
    record.imagePath = "wechat.exe";
    return record;
}

int main() {
    WindowController controller;
    controller.rescueRollbackPending_ = Record();
    controller.rescueRollbackRetryAt_ = 1000;
    tickNow = 500;
    if (controller.RetryPendingRescueRollback()) return 1;
    if (!controller.rescueRollbackPending_ || upsertCalls != 0) return 2;

    tickNow = 1000;
    if (controller.RetryPendingRescueRollback()) return 3;
    if (controller.rescueRollbackRetryAt_ != 2000 || upsertCalls != 1) return 4;
    if (controller.rescueCleanupPending_) return 5;
    tickNow = 1999;
    if (controller.RetryPendingRescueRollback()) return 6;
    if (upsertCalls != 1) return 7;

    upsertSucceeds = true;
    tickNow = 2000;
    if (!controller.RetryPendingRescueRollback()) return 8;
    if (controller.rescueRollbackPending_ || controller.rescueRollbackRemovalPending_ ||
        !controller.rescueRecord_.has_value() ||
        controller.rescueRecord_->updatedAt != unixNow || upsertCalls != 2) return 9;
    if (controller.rescueCleanupPending_) return 10;

    controller.rescueRollbackPending_ = Record();
    controller.rescueRollbackRetryAt_ = 0;
    identityStatus = RescueIdentityStatus::unavailable;
    if (controller.RetryPendingRescueRollback()) return 11;
    if (!controller.rescueRollbackPending_) return 12;

    identityStatus = RescueIdentityStatus::mismatch;
    if (controller.RetryPendingRescueRollback()) return 13;
    if (controller.rescueRollbackPending_) return 14;

    controller.rescueRollbackPending_ = Record();
    identityStatus = RescueIdentityStatus::match;
    tokenValid = false;
    if (controller.RetryPendingRescueRollback()) return 15;
    if (controller.rescueRollbackPending_) return 16;
    tokenValid = true;

    // Rolling back to "no rescue record" is not cleanup: markers and the live
    // managed session remain owned while only the durable record removal retries.
    controller.rescueRecord_ = Record();
    controller.rescueRollbackRemovalPending_ = true;
    controller.rescueRollbackRemovalExpected_ = controller.rescueRecord_;
    controller.rescueRollbackRetryAt_ = 3000;
    tickNow = 2500;
    if (controller.RetryPendingRescueRollback()) return 17;
    if (!controller.rescueRollbackRemovalPending_ || removeCalls != 0) return 18;

    // A newer record for the same HWND must not be deleted, even when its
    // identity and stowed frame match the old payload.
    controller.rescueRecord_->workFrame.origin.x = 10;
    if (controller.RetryPendingRescueRollback()) return 19;
    if (controller.rescueRollbackRemovalPending_ || removeCalls != 0) return 20;

    controller.rescueRecord_ = Record();
    controller.rescueRollbackRemovalPending_ = true;
    controller.rescueRollbackRemovalExpected_ = controller.rescueRecord_;
    controller.rescueRollbackRetryAt_ = 3000;
    tickNow = 3000;
    if (controller.RetryPendingRescueRollback()) return 21;
    if (!controller.rescueRollbackRemovalPending_ || removeCalls != 1 ||
        controller.rescueRollbackRetryAt_ != 4000) return 22;
    if (controller.rescueCleanupPending_) return 23;

    tickNow = 3999;
    if (controller.RetryPendingRescueRollback()) return 24;
    if (removeCalls != 1) return 25;

    removeSucceeds = true;
    tickNow = 4000;
    if (!controller.RetryPendingRescueRollback()) return 26;
    if (controller.rescueRollbackRemovalPending_ || controller.rescueRecord_ ||
        controller.rescueCleanupPending_ || removeCalls != 2) return 27;
    return 0;
}
"""
        self.assertEqual(0, compile_and_run(program))

    def test_rollback_state_never_falls_through_to_session_cleanup(self):
        """Transition rollback and release cleanup remain separate state machines."""
        source = controller_source()
        header = (Path(__file__).resolve().parents[1] / "WindowController.h").read_text(encoding="utf-8")
        restore_previous = method(source, "RestorePreviousRescue")
        persist = method(source, "PersistCurrentRescue")
        reconcile = method(source, "ReconcileUserResize")
        reposition = method(source, "RepositionStowed")
        tick = method(source, "Tick")

        self.assertIn("rescueRollbackRemovalPending_", header)
        self.assertIn("rescueRollbackPending_.has_value() || rescueRollbackRemovalPending_", persist)
        self.assertNotIn("rescueCleanupPending_", restore_previous)
        self.assertIn("RestorePreviousRescue(previousRescue)", reconcile)
        self.assertNotIn("rescueCleanupPending_", reconcile)

        rollback_start = reposition.index("const auto rollbackRescue")
        rollback_end = reposition.index("const auto persistRecoveryGeometry", rollback_start)
        self.assertNotIn("rescueCleanupPending_", reposition[rollback_start:rollback_end])
        recovery_start = reposition.index("const auto persistRecoveryGeometry")
        recovery_end = reposition.index("const auto queueFocusReturn", recovery_start)
        self.assertNotIn("rescueCleanupPending_", reposition[recovery_start:recovery_end])

        retry_guard = "rescueRollbackPending_ || rescueRollbackRemovalPending_"
        self.assertIn(retry_guard, tick)
        identity_repair = tick.index("RepairTargetIdentityIfSafe(identityConflict)")
        retry_index = tick.index("RetryPendingRescueRollback")
        cleanup_gate = tick.index("if (!IsStowed())", retry_index)
        self.assertLess(identity_repair, retry_index)
        self.assertLess(retry_index, cleanup_gate)


    def test_pinned_recovery_intent_is_bound_to_new_collapse_transition(self):
        """A newer transition cannot inherit an old explicit-collapse pin restore."""
        source = controller_source()
        start = method(source, "StartAnimatedMove")
        collapse = method(source, "Collapse")
        explicit = method(source, "CollapseExplicitly")
        self.assertIn("bool restorePinnedOnFailure", start)
        self.assertIn("state.restorePinnedOnFailure =", start)
        self.assertIn("kind == AnimationKind::collapsing && restorePinnedOnFailure", start)
        self.assertIn("bool restorePinnedOnFailure", collapse)
        self.assertIn("previousRecord, restorePinnedOnFailure", collapse)
        self.assertIn("const bool collapsed = Collapse(wasPinned);", explicit)
        self.assertNotIn("animation_->restorePinnedOnFailure", explicit)

    def test_focus_return_prefers_saved_pre_stow_window(self):
        """The saved foreground window must win before a fresh z-order scan."""
        source = controller_source()
        returned = method(source, "ReturnFocus")
        saved_check = returned.index("IsUsableTarget(focusReturnWindow_")
        candidate_scan = returned.index("FindFocusCandidates(")
        self.assertLess(saved_check, candidate_scan)
        self.assertIn("focusReturnWindow_ != target_", returned)
        self.assertIn("focusReturnWindow_ = candidate", returned)

        expand = method(controller_source(), "Expand")
        self.assertIn("focusReturnWindow_ == target_", expand)

        stow = controller_source()
        initialize = stow[stow.index("const auto initializeManagedState"):
                           stow.index("const auto retainRecoveryState", stow.index("const auto initializeManagedState"))]
        self.assertIn("previousForeground != target", initialize)

    def test_focus_return_waits_for_async_foreground_confirmation(self):
        """An accepted activation must not fall through to another window."""
        returned = method(controller_source(), "ReturnFocus")
        accepted = returned.index("if (!HandOffForeground(candidate, nullptr))")
        confirmed = returned.index("if (GetForegroundWindow() == candidate)", accepted)
        retry = returned.index("ScheduleFocusReturnRetry();", confirmed)
        next_candidate = returned.index("continue;", accepted)
        self.assertLess(accepted, confirmed)
        self.assertLess(confirmed, retry)
        self.assertLess(next_candidate, confirmed)
        self.assertNotIn("SetForegroundWindowChecked(candidate)", returned)

    def test_reveal_focus_has_bounded_cross_thread_fallback(self):
        """Hover reveal may bridge Win32 input queues, but only temporarily."""
        source = controller_source()
        start = source.index("bool WindowController::ActivateTargetForReveal")
        end = source.index("\n}\n\nHANDLE WindowController::Marker", start)
        reveal = source[start:end]
        self.assertIn("GetGUIThreadInfo", reveal)
        self.assertIn("focusTarget", reveal)
        self.assertIn("HandOffForeground(target, focusTarget)", reveal)
        handoff = method(source, "HandOffForeground")
        self.assertIn("AttachThreadInput(currentThread, targetThread, FALSE)", handoff)
        self.assertIn("AttachThreadInput(currentThread, foregroundThread, FALSE)", handoff)
        self.assertNotIn("HWND_TOPMOST", handoff)

    def test_only_the_handoff_helper_calls_set_foreground_window(self):
        """A denied SetForegroundWindow flashes the target's taskbar button.

        Every controller activation must go through HandOffForeground, which
        only issues the call while it holds foreground rights.
        """
        source = controller_source()
        handoff = method(source, "HandOffForeground")
        outside = source.replace(handoff, "")
        code = "\n".join(re.sub(r'L"(?:[^"\\]|\\.)*"', '""', line.split("//", 1)[0])
                         for line in outside.splitlines())
        self.assertNotIn("SetForegroundWindow(", code)
        self.assertNotIn("SetForegroundWindowChecked", code)

    def test_denied_handoff_never_reaches_set_foreground_window(self):
        """Compile the real helper against a scripted Win32 foreground model."""
        handoff = method(controller_source(), "HandOffForeground")
        handoff = handoff.replace("bool WindowController::HandOffForeground",
                                  "bool HandOffForeground", 1)
        program = r"""
#include <cassert>
#include <set>
using HWND = int; using DWORD = unsigned; using BOOL = int;
constexpr BOOL TRUE = 1, FALSE = 0;
HWND foreground = 0; DWORD self = 10; bool attachAllowed = true;
std::set<DWORD> attached; int setCalls = 0, unprivileged = 0;
DWORD ThreadOf(HWND w) { return w == 0 ? 0 : (w == 99 ? self : 100 + w); }
BOOL IsWindow(HWND w) { return w != 0; }
BOOL IsWindowVisible(HWND) { return TRUE; }
BOOL IsIconic(HWND) { return FALSE; }
HWND GetForegroundWindow() { return foreground; }
DWORD GetCurrentThreadId() { return self; }
DWORD GetWindowThreadProcessId(HWND w, DWORD*) { return ThreadOf(w); }
BOOL AttachThreadInput(DWORD, DWORD to, BOOL on) {
    if (!on) { attached.erase(to); return TRUE; }
    if (!attachAllowed) return FALSE;
    attached.insert(to); return TRUE;
}
BOOL SetForegroundWindow(HWND w) {
    ++setCalls;
    const bool rights = foreground == 0 || ThreadOf(foreground) == self ||
                        attached.count(ThreadOf(foreground)) != 0;
    if (!rights) { ++unprivileged; return FALSE; } // Windows flashes here.
    foreground = w; return TRUE;
}
BOOL BringWindowToTop(HWND) { return TRUE; }
HWND SetActiveWindow(HWND w) { return w; }
HWND SetFocus(HWND w) { return w; }
""" + handoff + r"""
int main() {
    foreground = 2; attachAllowed = false;            // background, attach refused
    assert(!HandOffForeground(1, 0) && setCalls == 0 && foreground == 2);
    attachAllowed = true;                             // background, attach works
    assert(HandOffForeground(1, 0) && foreground == 1 && attached.empty());
    foreground = 99; setCalls = 0;                    // Ledge owns the foreground
    assert(HandOffForeground(3, 0) && setCalls == 1 && attached.empty());
    foreground = 0;                                   // nobody owns it
    assert(HandOffForeground(4, 0) && foreground == 4);
    foreground = 4; setCalls = 0;                     // already foreground
    assert(HandOffForeground(4, 0) && setCalls == 0);
    assert(unprivileged == 0);
}
"""
        with tempfile.TemporaryDirectory() as directory:
            src = Path(directory) / "handoff.cpp"
            exe = Path(directory) / "handoff"
            src.write_text(program, encoding="utf-8")
            subprocess.run(shlex.split(os.environ.get("CXX", "c++")) +
                           ["-std=c++20", "-Wall", "-Werror", str(src), "-o", str(exe)],
                           check=True)
            self.assertEqual(subprocess.run([str(exe)], check=False).returncode, 0)

    def test_hover_rehome_failures_do_not_gate_focus_return_on_click_grace(self):
        rehome = method(controller_source(), "RepositionStowed")
        self.assertNotIn("if (!replayed && transition.afterReveal)", rehome)
        self.assertNotIn("if (transition.afterReveal)", rehome)
        self.assertNotIn("if (replayAfterReveal)", rehome)

    def test_hover_activates_before_motion_and_completion_does_not_steal_focus(self):
        """Execute the real focus blocks with a controlled foreground API.

        This checks ordering/intent, not Windows foreground-lock permission.
        """
        source = controller_source()
        expand = method(source, "Expand")
        start = expand.index("    // macOS activates")
        finish = expand.index("    if (config_.slideDurationMs", start)
        preactivate = expand[start:finish]
        commit = method(source, "CommitExpanded")
        start = commit.index("    const bool focusSucceeded")
        complete = commit[start:commit.rfind("}")]
        program = r'''
using HWND = int;
HWND target_ = 1, foreground = 2;
int attempts = 0;
bool allowed = true;
HWND GetForegroundWindow() { return foreground; }
bool HandOffForegroundStub(HWND target) {
    ++attempts;
    if (allowed) foreground = target;
    return allowed;
}
bool ActivateTargetForReveal(HWND target) {
    ++attempts;
    if (allowed) foreground = target;
    return allowed;
}
template<class... Args> void Log(const wchar_t*, Args...) {}
void Begin(bool afterReveal) {
''' + preactivate + r'''
}
void Complete() {
''' + complete + r'''
}
int main() {
    Begin(false); // Hover uses the same activation as explicit reveal.
    if (foreground != target_ || attempts != 1) return 1;
    foreground = 3; // User switches away during the animation.
    Complete();
    if (foreground != 3 || attempts != 1) return 2;
    Begin(true);
    if (foreground != target_ || attempts != 2) return 3;
    allowed = false; foreground = 2;
    Begin(false); // Denial must not become a tail-end focus retry.
    Complete();
    if (foreground != 2 || attempts != 3) return 4;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            src = Path(directory) / "focus.cpp"
            exe = Path(directory) / "focus"
            src.write_text(program, encoding="utf-8")
            subprocess.run(shlex.split(os.environ.get("CXX", "c++")) +
                           ["-std=c++20", str(src), "-o", str(exe)], check=True)
            result = subprocess.run([str(exe)], check=False)
            self.assertEqual(result.returncode, 0,
                             "1=hover skipped activation; 2=completion stole focus; "
                             "3=explicit reveal; 4=denied focus retried")

    def test_first_snap_preview_uses_app_accent_before_controller_exists(self):
        """The first preview must use the same App tint as the managed rail."""
        source = COORDINATOR_SOURCE.read_text(encoding="utf-8")
        start = source.index("auto* controller = Find(movePreviewWindow_);")
        preview = source[start:source.index("snapPreview_.Show", start)]
        self.assertIn("config_.ConfiguredIndicatorColor(movePreviewImagePath_)", preview)
        self.assertIn("customColor ? *customColor", preview)
        self.assertIn("EdgeIndicator::AppAccentColor(movePreviewImagePath_)", preview)

    def test_single_indicator_uses_managed_window_height(self):
        """The single-window rail must follow the target frame, not a fixed cap."""
        source = INDICATOR_SOURCE.read_text(encoding="utf-8")
        layout_start = source.index("bool EdgeIndicator::ApplyLayout(bool show)")
        layout_end = source.index("\n}\n\nvoid EdgeIndicator::SetPinned", layout_start)
        layout = source[layout_start:layout_end]

        self.assertIn(
            "const LONG targetHeight = std::max<LONG>(1L, targetRect_.bottom - targetRect_.top);",
            layout,
        )
        self.assertIn(": std::min(targetHeight, workHeight);", layout)
        self.assertNotIn("ScaleLogical(180", layout)
        self.assertNotIn("ScaleLogical(48", layout)

        # Keep the arithmetic contract executable on the host test runner. A
        # 900 px window must remain 900 px, while a window taller than the
        # work area must stop at the usable work-area height.
        program = r"""
#include <algorithm>
struct RECT { long left, top, right, bottom; };
long SingleIndicatorHeight(const RECT& target, const RECT& work) {
    const long workHeight = work.bottom - work.top;
    const long targetHeight = std::max<long>(1L, target.bottom - target.top);
    const long naturalHeight = std::min(targetHeight, workHeight);
    return std::min(naturalHeight, workHeight);
}
int main() {
    if (SingleIndicatorHeight({0, 100, 800, 1000}, {0, 0, 1920, 1080}) != 900) return 1;
    if (SingleIndicatorHeight({0, 0, 800, 1600}, {0, 0, 1920, 1080}) != 1080) return 2;
    if (SingleIndicatorHeight({0, 0, 800, 0}, {0, 0, 1920, 1080}) != 1) return 3;
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-single-indicator-geometry-") as directory:
            cpp = Path(directory) / "indicator.cpp"
            executable = Path(directory) / ("indicator.exe" if os.name == "nt" else "indicator")
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            self.assertEqual(subprocess.run([str(executable)], check=False).returncode, 0)

    def test_foreground_requires_target_authorization(self):
        source = controller_source()
        program = r"""
using HWND = int;
bool iconic = false;
HWND TopLevelWindow(HWND window) { return window; }
bool IsIconic(HWND) { return iconic; }
class WindowController {
public:
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::stowed;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    bool userMoveInProgress_ = false;
    bool indicatorHiddenForMinimize_ = false;
    bool maximizedSuspended_ = false;
    HWND target_ = 1;
    bool minimizedRevealQueued_ = false;
    int expands = 0, rescues = 0, requested = 0;
    void HandleMinimizedTarget() { ++rescues; }
    void RequestRevealAfterMinimize() { ++requested; }
    void Expand(bool) { ++expands; }
    void HandleForeground(HWND, bool);
};
""" + method(source, "HandleForeground") + r"""
int main() {
    WindowController c;
    // Unrelated taskbar fallback, including repeated foreground notifications.
    for (int i = 0; i != 20; ++i) c.HandleForeground(1, false);
    if (c.expands != 0) return 1;
    c.HandleForeground(2, true);
    if (c.expands != 0) return 2;
    c.HandleForeground(1, true);
    if (c.expands != 1) return 3;
    c.placement_ = WindowController::Placement::expanded;
    c.HandleForeground(1, true);
    if (c.expands != 1) return 4;
    iconic = true;
    c.HandleForeground(1, false);
    if (c.rescues != 1 || c.requested != 0) return 5;
    c.HandleForeground(1, true);
    if (c.rescues != 2 || c.requested != 1) return 6;
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-foreground-policy-") as directory:
            cpp = Path(directory) / "foreground.cpp"
            executable = Path(directory) / "foreground"
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            self.assertEqual(subprocess.run([str(executable)], check=False).returncode, 0)

    def test_taskbar_click_uses_target_authorization_not_foreground_stability(self):
        source = APP_SOURCE.read_text(encoding="utf-8")
        dispatch = source[source.index("void App::DispatchTaskbarClick"):
                           source.index("void App::", source.index("void App::DispatchTaskbarClick") + 1)]
        self.assertIn("taskbar::MatchManaged(*postHit, live, taskbarToggleCursor_)", dispatch)
        self.assertIn("taskbarToggleIntent_.Consume", dispatch)
        self.assertNotIn("GetForegroundWindow() != click.foreground", dispatch)
        self.assertIn("ReplayTaskbarClick(taskbarClick_.downPoint, taskbarClick_.point)", dispatch)
        self.assertIn("taskbarToggleCursor_ = {click.target, click.session}", dispatch)

    def test_taskbar_button_identity_resolves_through_the_shell_namespace(self):
        # A pinned or self-declared desktop app publishes an opaque identity
        # token on its taskbar button; only the shell's AppsFolder namespace
        # maps that token to the executable it launches. The worker must
        # resolve it and MatchManaged must require an exact executable match.
        native_dir = APP_SOURCE.parent
        intent_header = (native_dir / "TaskbarIntent.h").read_text(encoding="utf-8")
        intent_source = (native_dir / "TaskbarIntent.cpp").read_text(encoding="utf-8")
        app_source = APP_SOURCE.read_text(encoding="utf-8")
        self.assertIn("std::wstring executablePath;", intent_header)
        self.assertIn('std::wstring parsing(L"shell:AppsFolder\\\\");', intent_source)
        self.assertIn("item->GetString(kLinkTargetParsingPath, &value)", intent_source)
        self.assertIn("if (!FullPath(candidate)) return false;", intent_source)
        self.assertIn("hit->executablePath = ExecutableForApp(appId);", intent_source)
        self.assertIn("(!shellTarget.empty() && SamePath(shellTarget, identity.executablePath))",
                      intent_source)
        # Two separate bugs made every taskbar click unclaimable: the census was
        # validated without its image path (rejected outright, so nothing was
        # ever published) and the button cache was accepted only inside one
        # worker period (a coin flip at click time).
        self.assertIn("identity.processCreationTime,\n                                        identity.executablePath);",
                      app_source)
        self.assertIn("kTaskbarButtonAgeMs", app_source)
        self.assertIn("IsFreshTaskbarSample(now, targets->observedAt, kTaskbarCensusAgeMs)",
                      app_source)
        self.assertNotIn("taskbarTargets_.reset();\n    taskbarRefreshing_ = true;", app_source)

    def test_taskbar_rotation_cursor_is_session_bound(self):
        native_dir = APP_SOURCE.parent
        intent_header = (native_dir / "TaskbarIntent.h").read_text(
            encoding="utf-8"
        )
        intent_source = (native_dir / "TaskbarIntent.cpp").read_text(
            encoding="utf-8"
        )
        app_source = APP_SOURCE.read_text(encoding="utf-8")
        app_header = (native_dir / "App.h").read_text(encoding="utf-8")
        self.assertIn("struct RotationCursor", intent_header)
        self.assertIn("target.sessionToken == preferredTarget.sessionToken", intent_source)
        self.assertIn("taskbar::RotationCursor taskbarToggleCursor_", app_header)

    def test_taskbar_stale_swallow_does_not_consume_next_physical_down(self):
        source = APP_SOURCE.read_text(encoding="utf-8")
        handler = source[source.index("bool App::HandleTaskbarMouse"):
                         source.index("void App::DispatchTaskbarClick")]
        stale_down = handler[handler.index("if (message == WM_LBUTTONDOWN && taskbarSwallowUp_)"):
                             handler.index("if (message == WM_LBUTTONUP && taskbarSwallowUp_)")]
        self.assertIn("taskbarSwallowUp_ = false", stale_down)
        self.assertNotIn("return true", stale_down)

    def test_update_handoff_restores_an_expanded_window_as_managed(self):
        # Tick() returns early for a controller that is not stowed. An expanded
        # handoff record that came back "expanded but not stowed" was never
        # watched again: after an update the window stayed open for good.
        source = controller_source()
        replay = method(source, "RestoreFromUpdateHandoff")
        start = replay.index("    if (record.expanded) {")
        expanded_branch = replay[start:replay.index("    } else {", start)]
        self.assertIn("placement_ = Placement::expanded;", expanded_branch)

    def test_reposition_stops_after_minimize_enters_geometry_recovery(self):
        source = controller_source()
        reposition = method(source, "RepositionStowed")
        start = reposition.index("    if (minimized && !minimizedRevealQueued_)")
        end = reposition.index("\n    HMONITOR monitor", start)
        # Compile the actual post-handler admission block. The sentinel models
        # reaching the later minimized rehome branch that installs suspension;
        # this test does not simulate the rest of the Win32 geometry adapter.
        program = r"""
struct RepositionProbe {
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::stowed;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    bool minimized = true, indicatorHiddenForMinimize_ = false;
    int target_ = 1, mode = 0;
    bool minimizedPlacementRetryPending_ = false;
    unsigned long long geometryRestoreRetryAt_ = 0;
    bool minimizedRevealQueued_ = false;
    void HandleMinimizedTarget() {
        if (mode == 1) geometryRestoreRetryAt_ = 1000;
        if (mode == 2) minimizedPlacementRetryPending_ = true;
        if (mode == 3) { placement_ = Placement::floating; target_ = 0; }
    }
    bool Run() {
""" + reposition[start:end] + r"""
        indicatorHiddenForMinimize_ = true;
        return true;
    }
};
int main() {
    for (int mode = 0; mode != 4; ++mode) {
        RepositionProbe probe;
        probe.mode = mode;
        const bool result = probe.Run();
        if (result != (mode == 0 || mode == 3)) return 10 + mode;
        if (probe.indicatorHiddenForMinimize_ != (mode == 0)) return 20 + mode;
    }
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-reposition-recovery-") as directory:
            cpp = Path(directory) / "reposition.cpp"
            executable = Path(directory) / ("reposition.exe" if os.name == "nt" else "reposition")
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            result = subprocess.run([str(executable)], check=False)
            self.assertEqual(result.returncode, 0,
                             "minimize recovery must stop rehome before suspension is installed")

    def test_maximize_preempts_animation_rehome_and_pending_focus(self):
        source = controller_source()
        tick = method(source, "Tick")
        # Exercise the actual tick routing up to ordinary geometry/hover work.
        tick_prefix = tick[:tick.index("    const ULONGLONG tickNow")]
        reposition = method(source, "RepositionStowed")
        reposition_prefix = reposition[:reposition.index("    const ULONGLONG now")]
        program = r"""
#include <algorithm>
#include <optional>
using HWND = int;
using ULONGLONG = unsigned long long;
constexpr int VK_LBUTTON = 1;
constexpr ULONGLONG kUserMoveWatchdogMs = 200;
constexpr ULONGLONG kIndicatorRetryDelayMs = 250;
constexpr ULONGLONG IdentityRepairRetryDelay(int) { return kIndicatorRetryDelayMs; }
bool zoomed = false, iconic = false;
bool IsIconic(HWND) { return iconic; }
bool IsWindow(HWND window) { return window != 0; }
int GetAsyncKeyState(int) { return 0; }
ULONGLONG GetTickCount64() { return 100; }
template<class... T> void Log(const wchar_t*, T...) {}
struct Surface { void Tick() {} void Hide() {} };
class WindowController {
public:
    int target_ = 1, animationWrites = 0, focusWrites = 0, rehomeWrites = 0;
    int minimizedCalls = 0, resumeCalls = 0;
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::expanded;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    bool pinned_ = true;
    bool rescueCleanupPending_ = false, rescueRollbackPending_ = false;
    bool rescueRollbackRemovalPending_ = false;
    bool minimizedPlacementRetryPending_ = false;
    bool indicatorHiddenForMinimize_ = false, maximizedSuspended_ = false;
    bool userMoveInProgress_ = false, userMoveIsMouseDrag_ = false;
    ULONGLONG userMoveStartedAt_ = 0, geometryRestoreRetryAt_ = 0;
    bool hoverPending_ = false, indicatorHoverLocked_ = false;
    bool indicatorRecoveryPending_ = false, geometryCorrectionPending_ = false;
    bool stowedFromMaximize_ = true, focusReturnPending_ = true;
    ULONGLONG hoverStartedAt_ = 0, indicatorRetryAt_ = 0, focusReturnRetryAt_ = 50;
    int geometryUnresolvedRounds_ = 0, geometryCorrectionFights_ = 0;
    int focusReturnRetryCount_ = 1;
    ULONGLONG identityRepairRetryAt_ = 0;
    int identityRepairAttempts_ = 0;
    Surface pinControl_, indicator_;
    std::optional<int> animation_ = 1;
    bool HasValidTarget() { return true; }
    bool RepairTargetIdentityIfSafe(bool&) { return true; }
    void RetryPendingCleanup() {}
    bool RetryPendingRescueRollback() {
        return !rescueRollbackPending_ && !rescueRollbackRemovalPending_;
    }
    void RetryIndicatorIfNeeded() {}
    void ClearStowedState() { placement_ = Placement::floating; }
    void RetryMinimizedPlacementIfNeeded() {}
    void HandleMinimizedTarget() { ++minimizedCalls; }
    void RetryFocusReturnIfNeeded() { if (focusReturnPending_) ++focusWrites; }
    void RestoreIndicatorAfterMinimize() {}
    void RetryMinimizedExpand() {}
    void TickAnimation() { ++animationWrites; }
    void StowIfNearEdge(HWND, int, int, bool) {}
    bool TargetOwnsMonitor() { return zoomed; }
    void CancelAnimation() { animation_.reset(); }
    void SuspendMaximizedTarget();
    bool ResumeMaximizedTarget() { maximizedSuspended_ = false; ++resumeCalls; return true; }
    void Tick();
    bool RepositionStowed(bool allowDuringSettling);
};
""" + method(source, "SuspendMaximizedTarget") + "\n" + tick_prefix + r"""
}
""" + reposition_prefix + r"""
    (void)allowDuringSettling;
    ++rehomeWrites;
    return true;
}
int main() {
    // Maximize can arrive while expanding, stowing, or handing focus back.
    for (bool animated : {false, true}) {
        for (bool expanded : {false, true}) {
            WindowController c;
            c.placement_ = expanded ? WindowController::Placement::expanded : WindowController::Placement::stowed;
            if (!animated) c.animation_.reset();
            zoomed = true;
            c.Tick();
            if (!c.maximizedSuspended_ || c.animation_) return 1;
            if (c.animationWrites || c.focusWrites) return 2;
            if (c.focusReturnPending_ || c.focusReturnRetryAt_ || c.focusReturnRetryCount_) return 3;
            if (!c.IsStowed() || !c.pinned_) return 4;
        }
    }
    // WM_DISPLAYCHANGE/WM_DPICHANGED can beat the normal Tick observation.
    WindowController rehome;
    if (!rehome.RepositionStowed(true)) return 5;
    if (!rehome.maximizedSuspended_ || rehome.rehomeWrites) return 6;
    // A normal animation must keep advancing, and a normal rehome is admitted.
    zoomed = false;
    WindowController normal;
    normal.Tick();
    if (normal.animationWrites != 1 || normal.maximizedSuspended_) return 7;
    if (!normal.RepositionStowed(false) || normal.rehomeWrites != 1) return 8;
    // User dragging and minimized placement retain their existing authority.
    zoomed = true;
    WindowController moving;
    moving.animation_.reset();
    moving.userMoveInProgress_ = true;
    moving.Tick();
    if (moving.maximizedSuspended_) return 9;
    iconic = true;
    WindowController minimized;
    minimized.Tick();
    if (minimized.maximizedSuspended_ || minimized.minimizedCalls != 1) return 10;
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-maximize-priority-") as directory:
            cpp = Path(directory) / "priority.cpp"
            executable = Path(directory) / ("priority.exe" if os.name == "nt" else "priority")
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            self.assertEqual(subprocess.run([str(executable)], check=False).returncode, 0)

    def test_maximized_target_suspends_instead_of_releasing_the_session(self):
        """A maximize must suspend the managed placement, not end it.

        Regression: a managed window that the user maximized (Win+Up, the
        title-bar button, or a drag to the top edge) was released, so restoring
        it left an ordinary unmanaged window with no edge entry.
        """
        source = controller_source()
        program = r"""
#include <cstdio>
#include <optional>
using HWND = int;
using HANDLE = void*;
using UINT = unsigned;
struct RECT { long left, top, right, bottom; };
struct MONITORINFO { unsigned cbSize; RECT rcMonitor{}, rcWork{}; };
using BOOL = int;
constexpr BOOL TRUE = 1;
constexpr BOOL FALSE = 0;
constexpr unsigned MONITOR_DEFAULTTONEAREST = 2;
constexpr double kRevealGraceSeconds = 2.5;
template <class... Args> void Log(const wchar_t*, Args...) {}
struct Config { int collapseDwellMs = 220; };
using HMONITOR = HWND;
struct Watch {
    int begins = 0;
    bool afterReveal = false;
    double grace = 0.0;
    bool pinned = false;
    void begin(bool afterRevealArg, double, double graceArg, double) {
        ++begins;
        afterReveal = afterRevealArg;
        grace = graceArg;
    }
    void setPinned(bool value) { pinned = value; }
};
bool zoomed = false, iconic = false, readable = true;
using LONG_PTR = long long;
[[maybe_unused]] constexpr int GWL_STYLE = -16;
[[maybe_unused]] constexpr LONG_PTR WS_CAPTION = 0x00C00000;
LONG_PTR targetStyle = WS_CAPTION;
[[maybe_unused]] LONG_PTR GetWindowLongPtrW(HWND, int) { return targetStyle; }
RECT windowFrame{3000, 0, 3600, 500};
RECT monitorFrame{0, 0, 1920, 1080};
bool IsWindow(HWND) { return true; }
BOOL IsZoomed(HWND) { return zoomed ? TRUE : FALSE; }
bool IsIconic(HWND) { return iconic; }
HWND MonitorFromWindow(HWND, unsigned) { return 1; }
bool GetMonitorInfoW(HMONITOR, MONITORINFO* info) {
    info->rcMonitor = monitorFrame;
    info->rcWork = monitorFrame;
    return true;
}
bool IsRectAtLeastAsLarge(const RECT& frame, const RECT& bounds) {
    return frame.left <= bounds.left && frame.top <= bounds.top &&
           frame.right >= bounds.right && frame.bottom >= bounds.bottom;
}
double NowSeconds() { return 42.0; }
class WindowController {
public:
    HWND target_ = 1;
    bool maximizedSuspended_ = false;
    // ResumeMaximizedTarget() voids the stow-time maximize intent: after a
    // suspend/resume the user has chosen the frame themselves, so a later
    // "put the maximize back" would re-maximize a window they un-maximized.
    bool stowedFromMaximize_ = false;
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::stowed;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    std::optional<int> animation_;
    bool pinned_ = true;
    int repositionCalls = 0;
    bool repropositionAllowDuringSettling = false;
    bool repositionResult = true;
    bool animationCancelled = false;
    Watch expandedWatch_;
    Config config_;
    bool GetWindowRectChecked(HWND, RECT& rect) const { rect = windowFrame; return readable; }
    static bool IsFullscreenFrame(const RECT& frame, const RECT& monitor) noexcept;
    bool TargetOwnsMonitor() const;
    bool ResumeMaximizedTarget();
    bool RepositionStowed(bool allowDuringSettling) {
        ++repositionCalls;
        repropositionAllowDuringSettling = allowDuringSettling;
        return repositionResult;
    }
    void CancelAnimation() { animationCancelled = true; }
    bool LeaveMaximizeState();
};
""" + "\n".join(method(source, name) for name in (
            "IsFullscreenFrame", "TargetOwnsMonitor", "ResumeMaximizedTarget")) + r"""
int main() {
    WindowController c;

    // IsZoomed() wins even for an expanded session, whose frame legitimately
    // fills the work area (with an auto-hidden taskbar: the whole monitor).
    zoomed = true;
    c.placement_ = WindowController::Placement::expanded;
    if (!c.TargetOwnsMonitor()) return 1;

    // The auto-hide-taskbar false positive: an expanded window covering the
    // monitor rect is Ledge's own expanded placement, not a maximize.
    zoomed = false;
    if (c.TargetOwnsMonitor()) return 2;
    windowFrame = {0, 0, 1920, 1080};
    if (c.TargetOwnsMonitor()) return 15;
    // Browser fullscreen (Edge F11) of an expanded session: the frame covers
    // the monitor, IsZoomed stays false, and the caption is gone. It suspends
    // like a maximize, or the pointer could never leave and collapse it.
    targetStyle = 0;
    if (!c.TargetOwnsMonitor()) return 16;
    targetStyle = WS_CAPTION;

    // A collapsed session with a monitor-sized frame is an application
    // fullscreen (F11/player); it must suspend, not be corrected or released.
    c.placement_ = WindowController::Placement::stowed;
    windowFrame = {0, 0, 1920, 1080};
    if (!c.TargetOwnsMonitor()) return 3;
    // A full-monitor source of an initial stow is not a new fullscreen
    // decision. Actual IsZoomed must still preempt any in-flight transition.
    c.animation_ = 1;
    if (c.TargetOwnsMonitor()) return 13;
    zoomed = true;
    if (!c.TargetOwnsMonitor()) return 14;
    zoomed = false;
    c.animation_.reset();

    // A collapsed session at its edge is an ordinary managed frame.
    windowFrame = {1520, 0, 1920, 500};
    if (c.TargetOwnsMonitor()) return 4;
    readable = false;
    if (c.TargetOwnsMonitor()) return 5;
    readable = true;

    // Resume: the flag clears, the watcher gets a reveal grace period, and the
    // canonical geometry is re-derived through the settling-allowed path.
    c.maximizedSuspended_ = true;
    c.placement_ = WindowController::Placement::expanded;
    if (!c.ResumeMaximizedTarget()) return 6;
    if (c.maximizedSuspended_) return 7;
    if (c.repositionCalls != 1 || !c.repropositionAllowDuringSettling) return 8;
    if (c.expandedWatch_.begins != 1 || !c.expandedWatch_.afterReveal ||
        c.expandedWatch_.grace != kRevealGraceSeconds) return 9;
    if (!c.expandedWatch_.pinned) return 10;

    // A failed resume still clears the suspension: the frame is an ordinary
    // managed-geometry problem again and the audit owns it.
    c.maximizedSuspended_ = true;
    c.repositionResult = false;
    if (c.ResumeMaximizedTarget()) return 11;
    if (c.maximizedSuspended_) return 12;
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-maximize-suspension-") as directory:
            cpp = Path(directory) / "maximize.cpp"
            executable = Path(directory) / ("maximize.exe" if os.name == "nt" else "maximize")
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            self.assertEqual(subprocess.run([str(executable)], check=False).returncode, 0)

    def test_drag_maximize_is_classified_before_the_resize_branch(self):
        """A drag-to-top maximize must not be adopted as a resize.

        ReconcileUserResize() would take the monitor-sized frame as the managed
        geometry, persist it into the rescue record, and leave the session
        expanded over a maximized window.
        """
        source = controller_source()
        stow = method(source, "StowIfNearEdge")
        suspend = stow.index("SuspendMaximizedTarget()")
        resize = stow.index("ReconcileUserResize(frame")
        self.assertLess(suspend, resize,
                        "the maximize suspension must precede the resize branch")
        branch = stow[stow.index("IsZoomed(target_) || IsFullscreenFrame(frame, info.rcMonitor)"):]
        branch = branch[:branch.index("}")]
        self.assertIn("SuspendMaximizedTarget()", branch)
        self.assertNotIn("ReleaseInPlace", branch,
                         "a maximized drag must suspend the session, not release it")

    def test_live_identity_loss_is_repaired_before_takeover_can_be_dropped(self):
        source = controller_source()
        tick = method(source, "Tick")
        repair = method(source, "RepairTargetIdentityIfSafe")
        has_valid = method(source, "HasValidTarget")

        invalid = tick.index("if (IsStowed() && !HasValidTarget())")
        repaired = tick.index("RepairTargetIdentityIfSafe(identityConflict)", invalid)
        rollback = tick.index("RetryPendingRescueRollback()", repaired)
        cleared = tick.index("ClearStowedState();", repaired)
        self.assertLess(repaired, rollback)
        self.assertLess(repaired, cleared)
        self.assertIn("if (!identityConflict && target_ && IsWindow(target_))", tick[repaired:cleared])
        self.assertIn("retaining takeover", tick)
        # A lasting failure must not reopen the process and log on every
        # 8-250 ms tick: back off before the repair, log once per episode.
        backoff = tick.index("now < identityRepairRetryAt_) return;", invalid)
        self.assertLess(backoff, repaired)
        self.assertIn("if (identityRepairAttempts_ == 1)", tick[repaired:cleared])
        self.assertIn("IdentityRepairRetryDelay(identityRepairAttempts_++)", tick[repaired:cleared])

        self.assertIn("processId != targetProcessId_", repair)
        self.assertIn("conflict = true", repair)
        self.assertIn("*processStart != targetProcessCreationTime_", repair)
        self.assertIn("conflicts(marker, expectedMarker)", repair)
        self.assertIn("conflicts(token, expectedToken)", repair)
        self.assertIn("RestoreStowProperties", repair)
        self.assertIn("OwnerMarker(GetCurrentProcessId())", has_valid)

        # Explicit recovery entry points must use the same repair path as Tick.
        # Otherwise a one-sample GetPropW failure on an indicator click clears
        # the controller while the physical HWND is still off-screen.
        for entry_point in ("Restore", "Expand"):
            body = method(source, entry_point)
            invalid = body.index("if (!HasValidTarget())")
            repaired = body.index("RepairTargetIdentityIfSafe(identityConflict)", invalid)
            cleared = body.index("ClearStowedState();", repaired)
            self.assertLess(repaired, cleared)
            self.assertIn("!identityConflict && target_ && IsWindow(target_)",
                          body[repaired:cleared])
            self.assertIn("retaining takeover", body[repaired:cleared])

    def test_window_owner_marker_tracks_ledge_process_not_target_process(self):
        source = controller_source()
        stow = method(source, "StowAtEdge")
        has_valid = method(source, "HasValidTarget")
        cleanup = method(source, "RetryPendingCleanup")
        rollback = method(source, "RetryPendingRescueRollback")

        expected = "OwnerMarker(GetCurrentProcessId())"
        self.assertIn(expected, stow)
        self.assertIn(expected, has_valid)
        self.assertIn(expected, cleanup)
        self.assertIn(expected, rollback)
        self.assertNotIn("OwnerMarker(targetProcessId_)", has_valid)
        self.assertNotIn("OwnerMarker(targetProcessId_)", cleanup)
        self.assertNotIn("OwnerMarker(targetProcessId_)", rollback)

    def test_controller_authored_moves_do_not_begin_user_move_lifecycle(self):
        source = controller_source()
        coordinator = COORDINATOR_SOURCE.read_text(encoding="utf-8")
        move = method(source, "MoveTarget")
        animation = method(source, "TickAnimation")
        move_start = method(source, "HandleMoveSizeStarted")

        self.assertLess(move.index("RememberAuthoredMove(destination)"),
                        move.index("SetWindowPos"))
        self.assertLess(animation.index("RememberAuthoredMove(frame)"),
                        animation.index("SetWindowPos"))
        transition_guard = move_start.index(
            "!IsExpandedPlacement() || animation_.has_value() || geometryRestoreRetryAt_ != 0")
        suppression = move_start.index("IsMatchingAuthoredMove(isMouseDrag)")
        self.assertLess(transition_guard, suppression)
        self.assertLess(suppression, move_start.index("CancelAnimation()"))
        self.assertIn("if (isMouseDrag", method(source, "IsMatchingAuthoredMove"))

        end_signature = "void WindowCoordinator::HandleMoveSizeEnded("
        end_start = coordinator.index(end_signature)
        end_finish = coordinator.index(
            "\nvoid WindowCoordinator::HandleMoveSizeStarted(", end_start)
        move_end = coordinator[end_start:end_finish]
        admitted_guard = move_end.index(
            "controller && !controller->IsUserMoveInProgress()")
        release_path = move_end.index("StowIfNearEdge(window)")
        self.assertLess(admitted_guard, release_path)
        self.assertIn("EndMovePreview(window", move_end[admitted_guard:release_path])
        self.assertIn("without an admitted user move", move_end)

    def test_release_faults(self):
        source = controller_source()
        program = HARNESS + "\n" + "\n".join(
            method(source, name)
            for name in ("ReleaseInPlace", "ReleaseAfterGeometryFailure",
                         "RetryMinimizedPlacementIfNeeded")
        ) + "\n" + CASES
        with tempfile.TemporaryDirectory(prefix="ledge-controller-recovery-") as directory:
            cpp = Path(directory) / "recovery.cpp"
            executable = Path(directory) / ("recovery.exe" if os.name == "nt" else "recovery")
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            for scenario in (
                "offscreen", "hidden", "iconic", "unreadable", "identity_changed",
                "safe_current_frame", "restore_success", "restore_cleanup_pending",
                "marker_cleanup_failure", "record_cleanup_failure", "drag_stale_frame",
                "drag_hidden", "drag_iconic", "drag_reachable",
                "minimized_retry_exhausted", "minimized_retry_success",
            ):
                with self.subTest(scenario=scenario):
                    result = subprocess.run([str(executable), scenario], capture_output=True,
                                            text=True, check=False)
                    self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()

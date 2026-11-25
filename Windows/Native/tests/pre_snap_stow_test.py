"""An edge drop stows the window the user dragged, not Windows' snapped half.

Windows Snap resizes a window dropped on a screen edge before Ledge's
MOVESIZEEND handler runs, so the stow recorded the half-screen frame and "put
back" returned a half-screen window. This compiles the real PreSnapFrame
against Win32 doubles and checks that only the edge-drop path (the one that
passes an edge) uses it. How Snap and the placement behave was measured in a
Windows 11 ARM64 VM.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from controller_source import controller_source

SOURCE = controller_source()


def function(signature):
    start = SOURCE.index(signature)
    opening = SOURCE.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (SOURCE[end] == "{") - (SOURCE[end] == "}")
        end += 1
    return SOURCE[start:end]


HARNESS = r'''
#include <cassert>
#include <optional>
#define WINAPI
using BOOL = int; using LONG = long; using UINT = unsigned; using LONG_PTR = long long;
using HWND = void*; using HMODULE = void*; using HMONITOR = void*; using FARPROC = void*;
struct RECT { LONG left, top, right, bottom; };
struct POINT { LONG x, y; };
struct MONITORINFO { unsigned cbSize; RECT rcMonitor; RECT rcWork; unsigned dwFlags; };
struct WINDOWPLACEMENT { UINT length; UINT flags; UINT showCmd; POINT ptMin; POINT ptMax; RECT rcNormalPosition; };
constexpr int GWL_EXSTYLE = -20; constexpr LONG_PTR WS_EX_TOOLWINDOW = 0x80; constexpr unsigned MONITOR_DEFAULTTOPRIMARY = 1;
static BOOL arranged = 1; static bool exported = true; static LONG_PTR exStyle = 0;
static RECT normal{300, 250, 1200, 850}; static RECT work{0, 48, 2328, 1644};
BOOL WINAPI FakeIsWindowArranged(HWND) { return arranged; }
HMODULE GetModuleHandleW(const wchar_t*) { return reinterpret_cast<HMODULE>(1); }
FARPROC GetProcAddress(HMODULE, const char*) { return exported ? reinterpret_cast<FARPROC>(&FakeIsWindowArranged) : nullptr; }
BOOL GetWindowPlacement(HWND, WINDOWPLACEMENT* p) { p->rcNormalPosition = normal; return 1; }
LONG_PTR GetWindowLongPtrW(HWND, int) { return exStyle; }
HMONITOR MonitorFromPoint(POINT, unsigned) { return reinterpret_cast<HMONITOR>(1); }
BOOL GetMonitorInfoW(HMONITOR, MONITORINFO* info) { info->rcWork = work; return 1; }
void OffsetRect(RECT* r, LONG dx, LONG dy) { r->left += dx; r->right += dx; r->top += dy; r->bottom += dy; }
// PRODUCTION
int main() {
    HWND w = reinterpret_cast<HWND>(9);
    // Workspace coordinates shift by the primary work area (taskbar on top here).
    auto frame = PreSnapFrame(w);
    assert(frame && frame->left == 300 && frame->top == 298 && frame->right == 1200 && frame->bottom == 898);
    exStyle = WS_EX_TOOLWINDOW;                        // tool windows report screen coordinates
    frame = PreSnapFrame(w);
    assert(frame && frame->top == 250);
    exStyle = 0;
    arranged = 0; assert(!PreSnapFrame(w));            // not snapped: keep the live frame
    arranged = 1; normal = {10, 10, 10, 20}; assert(!PreSnapFrame(w));   // empty placement
    return 0;
}
'''


class PreSnapStowTests(unittest.TestCase):
    def test_pre_snap_frame_reads_the_placement_only_for_arranged_windows(self):
        compiler = shutil.which("clang++") or shutil.which("g++")
        self.assertIsNotNone(compiler, "A C++ compiler is required")
        with tempfile.TemporaryDirectory(prefix="ledge-pre-snap-") as directory:
            source = Path(directory) / "test.cpp"
            source.write_text(HARNESS.replace(
                "// PRODUCTION", function("std::optional<RECT> PreSnapFrame(HWND target)")))
            binary = Path(directory) / "test"
            subprocess.run([compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror",
                            "-Wno-missing-field-initializers", str(source), "-o", str(binary)],
                           check=True)
            subprocess.run([str(binary)], check=True)

    def test_only_an_edge_drop_undoes_the_snap(self):
        stow = function("bool WindowController::StowAtEdge(")
        guard = stow.index("if (requestedEdge.has_value()) {")
        self.assertLess(guard, stow.index("PreSnapFrame(target)"))
        self.assertLess(stow.index("PreSnapFrame(target)"), stow.index("const int width = original.right - original.left;"))
        self.assertIn("StowAtEdge(target, std::nullopt,", SOURCE)  # the hotkey path passes no edge


if __name__ == "__main__":
    unittest.main()

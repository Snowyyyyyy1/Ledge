"""A hotkey stow never parks the window on the neighbouring display.

The hotkey has no drop to judge, so StowAtEdge picks the half the window is
nearer to. Without the seam exclusion the drag path already applies, a window
on the half next to an extended display was collapsed past the shared edge and
showed up on that display in full view. This compiles the real
IsSharedWorkAreaSeam against an EnumDisplayMonitors double, feeds it to Core's
stowEdge, and checks that StowAtEdge asks for both seams on the hotkey path.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from controller_source import controller_source

WINDOWS = Path(__file__).resolve().parents[2]
SOURCE = controller_source()


def function(signature):
    start = SOURCE.index(signature)
    opening = SOURCE.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (SOURCE[end] == "{") - (SOURCE[end] == "}")
        end += 1
    return SOURCE[start:end]


def block(signature):
    start = SOURCE.index(signature)
    return SOURCE[start:SOURCE.index("\n};", start) + 3]


HARNESS = r'''
#include <algorithm>
#include <cassert>
#include <cstdlib>
#include <vector>
#include "ledge/core.hpp"
#define CALLBACK
using BOOL = int; using LONG = long; using LPARAM = long long;
using HDC = void*; using HMONITOR = void*;
constexpr BOOL TRUE = 1, FALSE = 0;
struct RECT { LONG left, top, right, bottom; };
using LPRECT = RECT*;
struct MONITORINFO { unsigned cbSize; RECT rcMonitor; RECT rcWork; unsigned dwFlags; };
using MONITORENUMPROC = BOOL (*)(HMONITOR, HDC, LPRECT, LPARAM);
static std::vector<RECT> monitors;
HMONITOR Handle(std::size_t index) { return reinterpret_cast<HMONITOR>(index + 1); }
BOOL GetMonitorInfoW(HMONITOR monitor, MONITORINFO* info) {
    const RECT bounds = monitors[reinterpret_cast<std::size_t>(monitor) - 1];
    info->rcMonitor = bounds; info->rcWork = {bounds.left, bounds.top, bounds.right, bounds.bottom - 48};
    return TRUE;
}
BOOL EnumDisplayMonitors(HDC, LPRECT, MONITORENUMPROC callback, LPARAM parameter) {
    for (std::size_t index = 0; index < monitors.size(); ++index) {
        RECT bounds = monitors[index];
        if (!callback(Handle(index), nullptr, &bounds, parameter)) break;
    }
    return TRUE;
}
constexpr LONG kMonitorSeamTolerancePx = 1;
// PRODUCTION
using ledge::core::Edge;
std::optional<Edge> HotkeyEdge(std::size_t monitor, LONG windowLeft) {
    const RECT bounds = monitors[monitor];
    const ledge::core::Rect visible{{double(bounds.left), double(bounds.top)},
                                    {double(bounds.right - bounds.left), double(bounds.bottom - bounds.top - 48)}};
    const ledge::core::Rect frame{{double(windowLeft), 100.0}, {800.0, 600.0}};
    return ledge::core::stowEdge(frame, visible,
        IsSharedWorkAreaSeam(Handle(monitor), bounds, Edge::left),
        IsSharedWorkAreaSeam(Handle(monitor), bounds, Edge::right));
}
int main() {
    // Laptop with an extended display on its right.
    monitors = {{0, 0, 1920, 1080}, {1920, 0, 4480, 1440}};
    assert(HotkeyEdge(0, 1000) == Edge::left);    // nearer the seam: use the outer edge
    assert(HotkeyEdge(0, 100) == Edge::left);
    assert(HotkeyEdge(1, 2000) == Edge::right);   // on the extended display, same rule
    assert(HotkeyEdge(1, 3600) == Edge::right);
    // Extended display on the left, at negative coordinates and a vertical offset.
    monitors = {{0, 0, 1920, 1080}, {-2560, -360, 0, 1080}};
    assert(HotkeyEdge(0, 100) == Edge::right);
    assert(HotkeyEdge(1, -900) == Edge::left);
    // A display that only touches at a corner is not a neighbour.
    monitors = {{0, 0, 1920, 1080}, {1920, 1080, 3840, 2160}};
    assert(HotkeyEdge(0, 1000) == Edge::right);
    // Middle display of three: nowhere to stow.
    monitors = {{0, 0, 1920, 1080}, {-1920, 0, 0, 1080}, {1920, 0, 3840, 1080}};
    assert(!HotkeyEdge(0, 100).has_value());
    return 0;
}
'''


class SharedSeamStowTests(unittest.TestCase):
    def test_hotkey_edge_avoids_the_display_seam(self):
        compiler = shutil.which("clang++") or shutil.which("g++")
        self.assertIsNotNone(compiler, "A C++ compiler is required")
        production = "\n".join([
            block("struct SharedWorkAreaSeamContext {"),
            function("bool IntervalsOverlap("),
            function("BOOL CALLBACK FindSharedWorkAreaSeam("),
            function("bool IsSharedWorkAreaSeam("),
        ])
        with tempfile.TemporaryDirectory(prefix="ledge-seam-stow-") as directory:
            source = Path(directory) / "test.cpp"
            source.write_text(HARNESS.replace("// PRODUCTION", production))
            binary = Path(directory) / "test"
            subprocess.run([compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror",
                            "-Wno-missing-field-initializers",
                            "-I", str(WINDOWS / "Core" / "include"),
                            str(source), str(WINDOWS / "Core" / "src" / "core.cpp"),
                            "-o", str(binary)],
                           check=True)
            subprocess.run([str(binary)], check=True)

    def test_hotkey_stow_checks_both_seams_before_collapsing(self):
        stow = function("bool WindowController::StowAtEdge(")
        choice = stow.index("ledge::core::stowEdge(")
        self.assertIn("IsSharedWorkAreaSeam(monitor, info.rcMonitor, ledge::core::Edge::left)", stow)
        self.assertIn("IsSharedWorkAreaSeam(monitor, info.rcMonitor, ledge::core::Edge::right)", stow)
        self.assertLess(choice, stow.index("ledge::core::collapsedOrigin(edge_"))
        self.assertNotIn("value_or(ledge::core::stowEdge", stow)


if __name__ == "__main__":
    unittest.main()

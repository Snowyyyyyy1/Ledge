"""Compile the production taskbar census filter against window doubles.

The census counts every window that could own a taskbar button, so a window
from the same process as a stowed window makes its button ambiguous. File
Explorer's hover preview is a NOACTIVATE popup in explorer.exe; counting it
made every File Explorer click after a one-second hover fall through to the
shell (measured in a Windows 11 VM). This proves the filter follows the
documented shell rule; it does not prove which styles Explorer uses.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SOURCE = (Path(__file__).resolve().parents[1] / "App.cpp").read_text(encoding="utf-8")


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
using HWND = const struct Window*;
using LONG_PTR = long long;
using BOOL = int;
constexpr int GWL_EXSTYLE = -20;
constexpr LONG_PTR WS_EX_TOOLWINDOW = 0x80;
constexpr LONG_PTR WS_EX_APPWINDOW = 0x40000;
constexpr LONG_PTR WS_EX_NOACTIVATE = 0x08000000;
constexpr LONG_PTR WS_EX_TOPMOST = 0x8;
struct Window { bool visible; bool iconic; LONG_PTR exStyle; };
BOOL IsWindowVisible(HWND w) { return w->visible; }
BOOL IsIconic(HWND w) { return w->iconic; }
LONG_PTR GetWindowLongPtrW(HWND w, int index) { assert(index == GWL_EXSTYLE); return w->exStyle; }
// PRODUCTION
int main() {
    const Window app{true, false, 0};
    const Window minimized{false, true, 0};
    const Window hidden{false, false, 0};
    const Window tool{true, false, WS_EX_TOOLWINDOW};
    // Explorer's hover preview: Xaml_WindowedPopupClass, ex=0x08200008.
    const Window preview{true, false, WS_EX_NOACTIVATE | 0x00200000 | WS_EX_TOPMOST};
    const Window forcedNoActivate{true, false, WS_EX_NOACTIVATE | WS_EX_APPWINDOW};
    const Window forcedTool{true, false, WS_EX_TOOLWINDOW | WS_EX_APPWINDOW};
    assert(TaskbarCensusCanSee(&app));
    assert(TaskbarCensusCanSee(&minimized));
    assert(!TaskbarCensusCanSee(&hidden));
    assert(!TaskbarCensusCanSee(&tool));
    assert(!TaskbarCensusCanSee(&preview));
    assert(TaskbarCensusCanSee(&forcedNoActivate));
    assert(TaskbarCensusCanSee(&forcedTool));
    // Show/hide events are filtered on style alone: a real window that was
    // just hidden still invalidates the census, the preview never does.
    assert(CanOwnTaskbarButton(&hidden));
    assert(!CanOwnTaskbarButton(&preview));
    assert(!CanOwnTaskbarButton(&tool));
    return 0;
}
'''


class TaskbarCensusFilterTests(unittest.TestCase):
    def test_census_skips_windows_without_a_taskbar_button(self):
        compiler = shutil.which("clang++") or shutil.which("g++")
        self.assertIsNotNone(compiler, "A C++ compiler is required")
        production = "\n".join(function(signature) for signature in (
            "bool CanOwnTaskbarButton(HWND window) noexcept",
            "bool TaskbarCensusCanSee(HWND window) noexcept",
        ))
        with tempfile.TemporaryDirectory(prefix="ledge-census-filter-") as directory:
            source = Path(directory) / "test.cpp"
            source.write_text(HARNESS.replace("// PRODUCTION", production))
            binary = Path(directory) / "test"
            subprocess.run([compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror",
                            str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_census_events_ignore_windows_without_a_button(self):
        proc = function("void CALLBACK App::TaskbarCensusEventProc(")
        self.assertIn("!CanOwnTaskbarButton(window)", proc)
        self.assertLess(proc.index("!CanOwnTaskbarButton(window)"),
                        proc.index("InvalidateTaskbarTargets(true)"))


if __name__ == "__main__":
    unittest.main()

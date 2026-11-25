"""Executable source-extracted regressions for accepted monitor attribution.

The Native target needs the Windows SDK, so these tests compile small harnesses
from the production helper/method bodies on macOS. They exercise the policy in
portable stubs; they are not live Windows GUI or physical-topology acceptance.
"""

from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
from controller_source import controller_source


HEADER = Path(__file__).resolve().parents[1] / "WindowController.h"


def block(source: str, marker: str) -> str:
    start = source.index(marker)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start : index + 1]
    raise AssertionError(f"unterminated block: {marker}")


def method(source: str, name: str) -> str:
    return block(source, f"WindowController::{name}(")


def run_cpp(source: str) -> None:
    with tempfile.TemporaryDirectory(prefix="ledge-geometry-monitor-") as directory:
        root = Path(directory)
        cpp = root / "monitor_harness.cpp"
        binary = root / "monitor_harness"
        cpp.write_text(source, encoding="utf-8")
        compile_result = subprocess.run(
            ["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror", str(cpp), "-o", str(binary)],
            capture_output=True,
            text=True,
        )
        if compile_result.returncode != 0:
            raise AssertionError(compile_result.stderr)
        subprocess.run([str(binary)], check=True, capture_output=True, text=True)


class GeometryMonitorAttributionRegression(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = controller_source()
        cls.header = HEADER.read_text(encoding="utf-8")

    def test_source_contract_uses_the_accepted_stowed_monitor(self):
        reposition = method(self.source, "RepositionStowed")
        expand = method(self.source, "Expand")
        minimized = method(self.source, "HandleMinimizedTarget")
        collapse = method(self.source, "Collapse")
        self.assertIn("AcceptedStowedMonitor()", reposition)
        self.assertIn("AcceptedStowedMonitor()", expand)
        self.assertIn("AcceptedStowedMonitor()", minimized)
        self.assertIn("MonitorFromWindow(target_", collapse)
        self.assertIn("rescueRecord_->displayFrame", self.source)
        self.assertIn("HMONITOR AcceptedStowedMonitor() const", self.header)

    def test_external_monitor_added_at_peek_does_not_replace_accepted_bounds(self):
        rect_match = block(self.source, "bool RectMatchesCoreBounds(")
        search_struct = block(self.source, "struct MonitorBoundsSearch {")
        callback = block(self.source, "BOOL CALLBACK FindMonitorWithBounds(")
        accepted = method(self.source, "AcceptedStowedMonitor")
        accepted_body = accepted[accepted.index("{") :]
        harness = textwrap.dedent(
            """
            #include <cstdint>
            #include <optional>
            #include <vector>

            using LONG = std::int32_t;
            using BOOL = int;
            using HMONITOR = void*;
            using HDC = void*;
            using LPARAM = std::intptr_t;
            using UINT = unsigned int;
            constexpr BOOL TRUE = 1;
            constexpr BOOL FALSE = 0;
            constexpr UINT MONITOR_DEFAULTTONEAREST = 2;
            #define CALLBACK

            struct RECT { LONG left; LONG top; LONG right; LONG bottom; };
            using LPRECT = RECT*;
            struct MONITORINFO { unsigned int cbSize; RECT rcMonitor; RECT rcWork; };
            namespace ledge::core {
            struct Rect {
                double x; double y; double width; double height;
                double minX() const { return x; }
                double minY() const { return y; }
                double maxX() const { return x + width; }
                double maxY() const { return y + height; }
            };
            }

            __RECT_MATCH__
            __SEARCH_STRUCT__;

            struct FakeMonitor { HMONITOR handle; RECT bounds; };
            std::vector<FakeMonitor> monitors;

            BOOL GetMonitorInfoW(HMONITOR monitor, MONITORINFO* info) {
                for (const auto& candidate : monitors) {
                    if (candidate.handle == monitor) {
                        info->rcMonitor = candidate.bounds;
                        info->rcWork = candidate.bounds;
                        return TRUE;
                    }
                }
                return FALSE;
            }

            using MonitorCallback = BOOL (*)(HMONITOR, HDC, RECT*, LPARAM);
            BOOL EnumDisplayMonitors(HDC, const RECT*, MonitorCallback callback, LPARAM parameter) {
                for (const auto& monitor : monitors) {
                    if (callback(monitor.handle, nullptr, nullptr, parameter) == FALSE) return TRUE;
                }
                return TRUE;
            }

            HMONITOR MonitorFromRect(const RECT* rect, UINT) {
                // The off-screen/peek rect is nearest to the newly attached B.
                return rect && rect->left >= 1918 ? reinterpret_cast<HMONITOR>(2)
                                                  : reinterpret_cast<HMONITOR>(1);
            }

            __CALLBACK__

            bool IsValidRect(const RECT& rect) noexcept {
                return rect.right > rect.left && rect.bottom > rect.top;
            }

            struct RescueRecord { ledge::core::Rect displayFrame; };
            class WindowController {
            public:
                std::optional<RescueRecord> rescueRecord_;
                RECT stowedRect_{};
                RECT originalRect_{};
                HMONITOR AcceptedStowedMonitor() const __ACCEPTED_BODY__
            };

            int main() {
                const HMONITOR monitorA = reinterpret_cast<HMONITOR>(1);
                const HMONITOR monitorB = reinterpret_cast<HMONITOR>(2);
                monitors = {{monitorA, {0, 0, 1920, 1080}}};

                WindowController controller;
                controller.rescueRecord_ = RescueRecord{{0.0, 0.0, 1920.0, 1080.0}};
                controller.stowedRect_ = {1918, 100, 1938, 900};
                if (controller.AcceptedStowedMonitor() != monitorA) return 1;

                // A new external monitor appears exactly where nearest-rect
                // attribution would point. Accepted bounds must still win.
                monitors.push_back({monitorB, {1920, 0, 3840, 1080}});
                if (controller.AcceptedStowedMonitor() != monitorA) return 2;

                // If the accepted display disappeared, the documented fallback
                // is the current stowed-rect attribution.
                monitors = {{monitorB, {1920, 0, 3840, 1080}}};
                controller.rescueRecord_->displayFrame = {-10000.0, -10000.0, 100.0, 100.0};
                controller.stowedRect_ = {2000, 100, 2020, 900};
                if (controller.AcceptedStowedMonitor() != monitorB) return 3;
                return 0;
            }
            """
        ).replace("__RECT_MATCH__", rect_match) \
         .replace("__SEARCH_STRUCT__", search_struct) \
         .replace("__CALLBACK__", callback) \
         .replace("__ACCEPTED_BODY__", accepted_body)
        run_cpp(harness)


if __name__ == "__main__":
    unittest.main()

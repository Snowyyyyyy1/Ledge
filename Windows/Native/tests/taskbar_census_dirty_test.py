"""Source-extracted regression tests for the taskbar census dirty gate.

These tests execute the pure gate seams from App.cpp. They do not exercise Win32,
UIA, Explorer, or the real 8 ms message timer; those boundaries still need a
Windows GUI run.
"""

from pathlib import Path
import os
import shlex
import subprocess
import tempfile
import textwrap
import unittest

NATIVE = Path(__file__).resolve().parents[1]
SOURCE = NATIVE / "App.cpp"


def function(source: str, signature: str) -> str:
    start = source.index(signature)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError(f"unterminated function: {signature}")


class TaskbarCensusDirtyGateTest(unittest.TestCase):
    def setUp(self):
        self.source = SOURCE.read_text()
        self.should_refresh = function(self.source, "bool ShouldRefreshTaskbarTargets(")
        self.observe_pointer = function(self.source, "void ObserveTaskbarPointerBand(")

    def run_cpp(self, body: str):
        program = textwrap.dedent(
            f"""
            #include <cassert>
            #include <cstdint>
            using ULONGLONG = std::uint64_t;
            {self.should_refresh}
            {self.observe_pointer}
            int main() {{
                {body}
                return 0;
            }}
            """
        )
        with tempfile.TemporaryDirectory(prefix="ledge-taskbar-dirty-") as directory:
            cpp = Path(directory) / "test.cpp"
            binary = Path(directory) / "test"
            cpp.write_text(program)
            subprocess.run(
                shlex.split(os.environ.get("CXX", "c++"))
                + ["-std=c++17", "-Wall", "-Wextra", "-Werror", str(cpp), "-o", str(binary)],
                check=True,
            )
            subprocess.run([str(binary)], check=True)

    def test_initial_dirty_and_invalidation_generation_require_refresh(self):
        self.run_cpp(
            """
            bool dirty = true;
            assert(ShouldRefreshTaskbarTargets(true, dirty, 0, 0, false, false));
            dirty = false;
            assert(ShouldRefreshTaskbarTargets(true, dirty, 2, 1, true, true));
            """
        )
        self.assertIn("bool taskbarTargetsDirty_ = true;", (NATIVE / "App.h").read_text())
        invalidate = self.source.split("void App::InvalidateTaskbarTargets", 1)[1].split(
            "// One line per second", 1
        )[0]
        self.assertIn("++taskbarCensusGeneration_;", invalidate)
        self.assertIn("taskbarTargets_.reset();", invalidate)

    def test_pointer_gate_and_pointer_entry(self):
        self.run_cpp(
            """
            bool dirty = true;
            bool wasInBand = false;
            ObserveTaskbarPointerBand(false, wasInBand, dirty);
            assert(!ShouldRefreshTaskbarTargets(false, dirty, 0, 0, false, false));
            ObserveTaskbarPointerBand(true, wasInBand, dirty);
            assert(dirty);
            dirty = false;
            ObserveTaskbarPointerBand(true, wasInBand, dirty);
            assert(!dirty);
            """
        )
        refresh = function(self.source, "void App::RefreshTaskbarTargets()")
        self.assertLess(refresh.index("PointerInTaskbarBand(kTaskbarBandMargin)"), refresh.index("CaptureTaskbarTargets"))
        self.assertIn("if (!pointerInBand ||", refresh)

    def test_stale_snapshot_refreshes_but_fresh_snapshot_is_noop(self):
        self.run_cpp(
            """
            assert(ShouldRefreshTaskbarTargets(true, false, 7, 7, true, false));
            assert(!ShouldRefreshTaskbarTargets(true, false, 7, 7, true, true));
            assert(ShouldRefreshTaskbarTargets(true, false, 7, 7, false, true));
            """
        )

    def test_controller_state_fingerprint_covers_uncounted_mutations(self):
        coordinator = (NATIVE / "WindowCoordinator.cpp").read_text()
        header = (NATIVE / "WindowCoordinator.h").read_text()
        refresh = function(self.source, "void App::RefreshTaskbarTargets()")
        self.assertIn("std::uint64_t TaskbarStateFingerprint() const noexcept;", header)
        self.assertIn("std::uint64_t WindowCoordinator::TaskbarStateFingerprint() const noexcept", coordinator)
        self.assertIn("windows_.TaskbarStateFingerprint()", refresh)
        for snippet in ("IsStowed()", "target()", "sessionToken()", "IsExpanded()"):
            self.assertIn(snippet, coordinator)
        self.assertIn("taskbarStateFingerprintInitialized_", (NATIVE / "App.h").read_text())
        self.assertIn("taskbarObservedStateFingerprint_ = stateFingerprint;", refresh)

    def test_internal_state_triggers_keep_invalidation_calls(self):
        required_snippets = (
            "windows_.RevealNext();\n                InvalidateTaskbarTargets();",
            "if (windows_.StowForeground(foreground)) {\n                        InvalidateTaskbarTargets();",
            "windows_.ToggleForeground(foreground);\n    InvalidateTaskbarTargets();",
            "if (collapsed) InvalidateTaskbarTargets();",
            "if (toggled) InvalidateTaskbarTargets();",
        )
        for snippet in required_snippets:
            self.assertIn(snippet, self.source)
        # Shell/taskbar and display/session boundaries remain explicit
        # invalidation sites; the dirty gate must not replace them.
        for snippet in (
            "g_app->InvalidateTaskbarTargets();",
            "InvalidateTaskbarTargets();\n        taskbarCache_.Invalidate();",
        ):
            self.assertIn(snippet, self.source)


if __name__ == "__main__":
    unittest.main()

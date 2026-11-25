"""Executable source-extracted regression for the native indicator reflow cache.

The Windows coordinator owns the real HWND/monitor work.  This test extracts
its cache decision and re-entry queue helpers, then exercises the same control
flow in a small portable C++ harness.  Source assertions keep the production
fingerprint contract explicit.
"""
from pathlib import Path
import os
import shlex
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "WindowCoordinator.cpp"


def function(source: str, name: str) -> str:
    start = source.index(f"bool {name}(")
    end = source.index("\n}", start) + 2
    return source[start:end]


class ReflowCacheRegression(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = SOURCE.read_text(encoding="utf-8")
        cls.skip = function(cls.source, "ShouldSkipIndicatorReflow")
        cls.queue = function(cls.source, "QueueIndicatorReflow")

    def test_fingerprint_contract_covers_every_layout_input(self):
        source = self.source
        start = source.index("bool WindowCoordinator::IndicatorLayoutFingerprintMatchesCache()")
        end = source.index("\n}\n\nvoid WindowCoordinator::CaptureIndicatorLayoutFingerprint", start) + 2
        fingerprint = source[start:end]
        for required in (
            "sessionToken()",
            "edge()",
            "stowedRect()",
            "IsIndicatorVisible()",
            "identity()",
            "MonitorFromRect",
            "GetMonitorInfoW",
            "rcWork",
            "indicatorShowTab",
            "indicatorIconSize",
            "indicatorRailWidth",
        ):
            with self.subTest(required=required):
                self.assertIn(required, fingerprint if required not in
                              ("indicatorShowTab", "indicatorIconSize", "indicatorRailWidth")
                              else source[start:source.index("ULONG_PTR WindowCoordinator::DestroyEventToken", start)])

        tick = source[source.index("void WindowCoordinator::Tick()"):
                      source.index("void WindowCoordinator::AuditStowedGeometry()")]
        self.assertIn("ReflowIndicators(false)", tick)

    def test_same_layout_skips_changed_layout_recalculates_and_reentry_adds_one_pass(self):
        harness = f"""
#include <cassert>
#include <cstdint>
#include <optional>
#include <string>

{self.skip}
{self.queue}

struct Layout {{
    std::uint64_t sessionToken = 41;
    int edge = 0;
    int top = 100;
    int bottom = 900;
    bool visible = true;
    int workLeft = 0;
    int workTop = 0;
    int workRight = 1920;
    int workBottom = 1080;
    std::string identity = "app.exe";
    bool showTab = true;
    double iconSize = 32.0;
    double railWidth = 3.0;
    bool operator==(const Layout& other) const {{
        return sessionToken == other.sessionToken && edge == other.edge &&
               top == other.top && bottom == other.bottom && visible == other.visible &&
               workLeft == other.workLeft && workTop == other.workTop &&
               workRight == other.workRight && workBottom == other.workBottom &&
               identity == other.identity && showTab == other.showTab &&
               iconSize == other.iconSize && railWidth == other.railWidth;
    }}
}};

struct Coordinator {{
    std::optional<Layout> cached{{Layout{{}}}};
    Layout current{{}};
    bool cacheValid = true;
    bool active = false;
    bool pending = false;
    int passes = 0;
    bool requestAgain = false;

    bool fingerprintMatches() const {{ return cached && *cached == current; }}

    void reflow(bool force = false) {{
        if (QueueIndicatorReflow(active, pending)) return;
        if (!force) {{
            const bool matches = fingerprintMatches();
            if (ShouldSkipIndicatorReflow(false, cacheValid, matches)) return;
        }}
        do {{
            pending = false;
            active = true;
            ++passes;
            if (requestAgain) {{
                requestAgain = false;
                reflow();
            }}
            active = false;
            cached = current;
            cacheValid = true;
        }} while (pending);
    }}
}};

int main() {{
    Coordinator stable;
    stable.reflow();
    assert(stable.passes == 0);

    const Layout baseline = stable.current;
    const auto changed_once = [&](auto mutate) {{
        Coordinator caseState;
        caseState.current = baseline;
        mutate(caseState.current);
        caseState.reflow();
        assert(caseState.passes == 1);
        caseState.reflow();
        assert(caseState.passes == 1);
    }};
    changed_once([](Layout& value) {{ ++value.sessionToken; }});
    changed_once([](Layout& value) {{ value.edge = 1; }});
    changed_once([](Layout& value) {{ ++value.top; }});
    changed_once([](Layout& value) {{ value.visible = false; }});
    changed_once([](Layout& value) {{ value.workRight = 2560; }});
    changed_once([](Layout& value) {{ value.identity = "other.exe"; }});
    changed_once([](Layout& value) {{ value.showTab = false; }});
    changed_once([](Layout& value) {{ value.iconSize = 48.0; }});
    changed_once([](Layout& value) {{ value.railWidth = 4.0; }});

    stable.requestAgain = true;
    stable.reflow(true);
    assert(stable.passes == 2);
    // The nested request is coalesced into exactly one follow-up pass.
    stable.reflow();
    assert(stable.passes == 2);
    return 0;
}}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-reflow-cache-") as directory:
            root = Path(directory)
            cpp = root / "reflow_cache.cpp"
            binary = root / ("reflow_cache.exe" if os.name == "nt" else "reflow_cache")
            cpp.write_text(harness, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(
                compiler + ["-std=c++17", "-Wall", "-Wextra", "-Werror", str(cpp), "-o", str(binary)],
                check=True,
            )
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()

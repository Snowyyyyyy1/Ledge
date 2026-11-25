#!/usr/bin/env python3
"""Source contracts for the pinned edge-indicator affordance."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
CPP = (ROOT / "Windows/Native/EdgeIndicator.cpp").read_text(encoding="utf-8")


def function_body(name: str, next_name: str) -> str:
    start = CPP.index(name)
    end = CPP.index(next_name, start)
    return CPP[start:end]


class EdgeIndicatorVisualContractTests(unittest.TestCase):
    def test_pinned_glyph_uses_filled_dpi_scaled_geometry(self) -> None:
        glyph = function_body("void DrawPinGlyph", "EdgeIndicator::~EdgeIndicator")
        self.assertIn("ScaleLogical", glyph)
        self.assertIn("RoundRect", glyph)
        self.assertIn("Polygon", glyph)
        self.assertNotIn("Ellipse", glyph)

    def test_rail_is_painted_and_hit_tested_before_optional_icon(self) -> None:
        paint = function_body("case WM_PAINT:", "case WM_ERASEBKGND:")
        hit_test = function_body("bool EdgeIndicator::HitTestVisibleRegion", "bool EdgeIndicator::IsPointInVisibleRegion")
        self.assertIn("iconSizeLogical_", paint)
        self.assertIn("DrawRounded(dc, icon", paint)
        self.assertLess(paint.index("FillRect(dc, &rail, railBrush)"), paint.index("if (showTab_)"))
        self.assertIn("PointInRoundedRect", hit_test)
        self.assertLess(hit_test.index("PtInRect(&rail, clientPoint)"), hit_test.index("if (!showTab_)"))
        for body in (paint, hit_test):
            self.assertIn("EdgeRailRect(bounds, rightEdge_, railWidthLogical_, dpi_)", body)

    def test_settings_only_hide_the_icon_not_the_rail(self) -> None:
        xaml = (ROOT / "Windows/Settings/Views/EdgePage.xaml").read_text(encoding="utf-8")
        strings = (ROOT / "Windows/Settings/Resources/UiStrings.zh-Hans.resx").read_text(encoding="utf-8")
        self.assertIn('Text="{StaticResource ShowARoundedAppIconWhileStowed}"', xaml)
        self.assertIn("关闭后仍保留边缘细条", strings)
        self.assertIn('Width="{x:Bind ViewModel.IndicatorRailWidth, Mode=OneWay}"', xaml)
        self.assertIn('Visibility="{x:Bind TabVisibility(ViewModel.IndicatorShowTab), Mode=OneWay}"', xaml)

    def test_rail_geometry_at_multiple_dpi_and_edges(self) -> None:
        compiler = shutil.which("c++")
        if compiler is None:
            self.skipTest("Portable C++ compiler unavailable; native build validates compilation")
        helper = function_body("RECT EdgeRailRect", "LONG ClampCoordinate")
        source = r"""
#include <algorithm>
#include <cassert>
using LONG = long;
using UINT = unsigned;
struct RECT { LONG left, top, right, bottom; };
LONG ScaleLogical(LONG value, UINT dpi) { return (value * (dpi ? dpi : 96) + 48) / 96; }
""" + helper + r"""
int main() {
    for (UINT dpi : {96u, 144u, 192u}) {
        const LONG width = ScaleLogical(32, dpi);
        const LONG railWidth = ScaleLogical(3, dpi);
        for (bool right : {false, true}) {
            const auto rail = EdgeRailRect({0, 0, width, 800}, right, 3, dpi);
            assert(rail.right - rail.left == railWidth);
            assert(rail.top == 0 && rail.bottom == 800);
            assert(right ? rail.right == width : rail.left == 0);
            // The transparent inner part of the host stays outside the rail.
            assert(right ? rail.left > 0 : rail.right < width);
        }
    }
    assert(EdgeRailRect({0,0,2,10}, true, 64,192).left == 0);
    assert(EdgeRailRect({0,0,32,10}, false, 0,96).right == 1);
    assert(EdgeRailRect({0,0,0,10}, false, 3,96).bottom == 0);
    assert(EdgeRailRect({0,0,32,0}, true, 3,96).right == 0);
    assert(EdgeRailRect({0,0,32,10}, false, 3,0).right == 3);
}
"""
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            (path / "rail.cpp").write_text(source)
            subprocess.run([compiler, "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            str(path / "rail.cpp"), "-o", str(path / "rail")], check=True)
            subprocess.run([str(path / "rail")], check=True)

    def test_pinned_glyph_is_placed_inside_the_tab(self) -> None:
        paint = function_body("case WM_PAINT:", "case WM_ERASEBKGND:")
        self.assertIn("const int pinInset", paint)
        self.assertIn("ScaleLogical(11, dpi_)", paint)
        self.assertIn("DrawPinGlyph(dc, pinX, pinY, dpi_", paint)

    def test_pin_state_remains_a_single_visual_transition(self) -> None:
        pinned = function_body("void EdgeIndicator::SetPinned", "void EdgeIndicator::RefreshHoverState")
        self.assertIn("if (pinned_ == pinned) return;", pinned)
        self.assertIn("SetVisualTarget(hovered_ || pinned_);", pinned)
        self.assertIn("InvalidateRect(window_, nullptr, FALSE);", pinned)


if __name__ == "__main__":
    unittest.main(verbosity=2)

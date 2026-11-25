#!/usr/bin/env python3
"""Source-level contracts for the Win32 pin-control visual path.

This intentionally stays outside CMake: the macOS host cannot compile the
Win32 target, but these checks still protect the narrow no-flicker contract.
"""

from pathlib import Path
import re
import unittest
from controller_source import controller_source


ROOT = Path(__file__).resolve().parents[3]
CPP = (ROOT / "Windows/Native/PinControl.cpp").read_text(encoding="utf-8")
HEADER = (ROOT / "Windows/Native/PinControl.h").read_text(encoding="utf-8")
CONTROLLER = controller_source()


def function_body(name: str, next_name: str) -> str:
    start = CPP.index(name)
    end = CPP.index(next_name, start)
    return CPP[start:end]


class PinControlVisualContractTests(unittest.TestCase):
    def test_caches_geometry_and_alpha_before_submitting_win32_updates(self) -> None:
        body = function_body(
            "void PinControl::ApplyFrameAndAlpha()",
            "void PinControl::Tick()",
        )
        self.assertIn("hasAppliedFrame_", HEADER)
        self.assertIn("hasAppliedAlpha_", HEADER)
        self.assertIn("const bool frameChanged", body)
        self.assertIn("const bool alphaChanged", body)
        self.assertIn("const bool needsShow", body)
        self.assertIn("if (!frameChanged && !alphaChanged && !needsShow) return;", body)
        self.assertIn("if (frameChanged || needsShow)", body)
        self.assertIn("if (needsShow) flags |= SWP_SHOWWINDOW;", body)
        self.assertNotIn("SWP_NOACTIVATE | SWP_SHOWWINDOW", body)

    def test_hide_and_show_are_explicit_boundaries(self) -> None:
        body = function_body(
            "void PinControl::SetVisibleTarget(bool visible)",
            "void PinControl::ApplyFrameAndAlpha()",
        )
        self.assertIn("HideIfVisible(window_);", body)
        self.assertNotIn("ShowWindow(window_, SW_SHOWNOACTIVATE)", body)
        self.assertIn("presented_ = true;", body)

    def test_tooltip_and_mouse_repaints_are_state_driven(self) -> None:
        tooltip = function_body(
            "void PinControl::UpdateTooltip()",
            "double PinControl::NowSeconds()",
        )
        self.assertIn("const bool textChanged", tooltip)
        self.assertIn("!textChanged", tooltip)

        mouse = function_body(
            "LRESULT PinControl::HandleMessage",
            "} // namespace ledge::native",
        )
        self.assertIn("const bool hoverChanged", mouse)
        self.assertIn("if (hoverChanged) InvalidateRect(window, nullptr, FALSE);", mouse)

    def test_glyph_is_dpi_scaled_and_uses_filled_geometry(self) -> None:
        glyph = function_body("void DrawPinGlyph", "bool IsLightColor")
        self.assertIn("ScaleLogical", glyph)
        self.assertIn("RoundRect", glyph)
        self.assertIn("Polygon", glyph)
        self.assertNotIn("Ellipse", glyph)
        self.assertRegex(CPP, r"DrawPinGlyph\(dc, centerX, centerY, dpi_, icon\)")

    def test_tab_states_match_macos(self) -> None:
        tab = function_body("void PinControl::PaintTab", "void PinControl::UpdateOutline")
        # Peek and pinned are the accent; extended-but-not-pinned is neutral
        # with an accent pin; a pale accent gets a dark pin when pinned.
        self.assertIn("COLORREF fill = accentColor_;", tab)
        self.assertIn("if (open && !pinned_)", tab)
        self.assertIn("SystemUsesDarkAppearance()", tab)
        self.assertIn("IsLightColor(accentColor_) ? MixColor(RGB(0, 0, 0), accentColor_, 75)", tab)
        self.assertIn("!pinned_ ? accentColor_", tab)
        # The press shrinks toward the window, and the window side is square.
        self.assertIn("width * 92 / 100", tab)
        self.assertIn("FillRect(dc, &flat, brush);", tab)
        self.assertIn("if (!open ||", tab)
        self.assertIn("kPeekAlpha", CPP)

    def test_peek_strip_lets_clicks_through(self) -> None:
        body = function_body("void PinControl::ApplyClickThrough()", "LONG PinControl::CurrentTabWidth()")
        self.assertIn("const bool clickThrough = !(extended_ || pinned_);", body)
        self.assertIn("WS_EX_TRANSPARENT", body)

    def test_outline_never_takes_input_or_focus(self) -> None:
        create = function_body("void PinControl::UpdateOutline", "void PinControl::HideOutline")
        self.assertIn("WS_EX_LAYERED | WS_EX_TRANSPARENT", create)
        self.assertIn("WS_EX_NOACTIVATE", create)
        self.assertIn("SWP_NOACTIVATE", create)
        proc = function_body("LRESULT CALLBACK PinControl::OutlineWindowProc", "void PinControl::Destroy()")
        self.assertIn("return HTTRANSPARENT;", proc)
        self.assertIn("return MA_NOACTIVATE;", proc)

    def test_dpi_reflow_uses_the_new_dpi_instead_of_reassigning_early(self) -> None:
        dpi = function_body(
            "case WM_DPICHANGED:",
            "case WM_MOUSEMOVE:",
        )
        self.assertIn("const UINT nextDpi", dpi)
        self.assertIn("accentColor_, nextDpi, outlineWanted_);", dpi)
        self.assertNotIn("dpi_ = nextDpi;", dpi)

    def test_tab_and_ring_follow_the_visible_frame(self) -> None:
        # GetWindowRect includes Win10/11's invisible resize borders; measured
        # in the VM, the tab then floated 13 px off a 200% window.
        calls = CONTROLLER.count("pinControl_.Update(")
        self.assertGreater(calls, 0)
        self.assertEqual(calls, CONTROLLER.count("pinControl_.Update(VisibleFrame(target_, expandedRect_),"))
        self.assertIn("DWMWA_EXTENDED_FRAME_BOUNDS", CONTROLLER)

    def test_non_activating_contract_remains_present(self) -> None:
        self.assertIn("WS_EX_NOACTIVATE", CPP)
        self.assertIn("return MA_NOACTIVATE", CPP)
        self.assertIn("SWP_NOACTIVATE", CPP)
        self.assertIn("TTF_SUBCLASS", CPP)


if __name__ == "__main__":
    unittest.main(verbosity=2)

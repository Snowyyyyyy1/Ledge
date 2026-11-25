"""Every Win32 popup menu follows the Windows app theme.

Popup menus stay light under the dark theme unless the process sets its
preferred app mode first, so a TrackPopupMenu call without a preceding
MatchMenusToAppTheme() in the same function shows a light menu next to the
dark flyout. This checks the source shape on any host; how the menu renders
was checked by screenshot in a Windows VM.
"""
from pathlib import Path
import re
import unittest

NATIVE = Path(__file__).resolve().parents[1]
CALL = re.compile(r"\bTrackPopupMenu\(")


def code(source):
    return re.sub(r"//[^\n]*", "", source)


class MenuThemeTests(unittest.TestCase):
    def test_each_popup_menu_matches_the_app_theme_first(self):
        calls = 0
        for path in sorted(NATIVE.glob("*.cpp")):
            source = code(path.read_text(encoding="utf-8"))
            for match in CALL.finditer(source):
                calls += 1
                function_start = source.rfind("\n}\n", 0, match.start())
                body = source[function_start:match.start()]
                self.assertTrue("MatchMenusToAppTheme();" in body,
                            f"{path.name}: TrackPopupMenu without MatchMenusToAppTheme()")
        self.assertGreaterEqual(calls, 3)

    def test_theme_switch_reads_the_same_setting_as_the_flyout(self):
        source = code((NATIVE / "TrayFlyout.cpp").read_text(encoding="utf-8"))
        start = source.index("void MatchMenusToAppTheme() noexcept")
        body = source[start:source.index("\n}\n", start)]
        self.assertIn("SystemUsesDarkAppearance()", body)
        self.assertIn("WindowsBuild() < 18362", body)
        self.assertIn("MAKEINTRESOURCEA(135)", body)
        self.assertIn("MAKEINTRESOURCEA(136)", body)


if __name__ == "__main__":
    unittest.main()

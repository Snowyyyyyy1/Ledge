"""Static layout contracts; these do not replace Windows visual acceptance."""
from pathlib import Path
import unittest
import re
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
NS = {"ui": "http://schemas.microsoft.com/winfx/2006/xaml/presentation"}
XNAME = "{http://schemas.microsoft.com/winfx/2006/xaml}Name"


class SettingsLayoutTests(unittest.TestCase):
    def test_navigation_matches_macos_three_sections(self):
        window = ET.parse(ROOT / "MainWindow.xaml")
        tags = [item.get("Tag") for item in window.findall(".//ui:NavigationViewItem", NS)]
        self.assertEqual(tags, ["applications", "edge", "system"])
        code = (ROOT / "MainWindow.xaml.cs").read_text(encoding="utf-8")
        for tag in tags:
            self.assertIn(f'["{tag}"] =', code)

    def test_palette_keeps_draft_input_out_of_config(self):
        page = ET.parse(ROOT / "Views/EdgePage.xaml")
        picker = page.find(".//ui:ColorPicker", NS)
        self.assertIsNotNone(picker)
        self.assertEqual(picker.get("IsAlphaEnabled"), "False")
        self.assertIsNone(picker.get("Color"))
        handlers = {node.get("Click") for node in page.findall(".//ui:Button", NS)}
        self.assertTrue({"ConfirmColor_Click", "CancelColor_Click", "PresetColor_Click"} <= handlers)
        for textbox in page.findall(".//ui:TextBox", NS):
            self.assertNotIn("IndicatorCustomColor", textbox.get("Text", ""))

    def test_indicator_preview_and_controls_use_icon_only_contract(self):
        page = ET.parse(ROOT / "Views/EdgePage.xaml")
        text = " ".join(
            [node.text or "" for node in page.iter()]
            + [value for node in page.iter() for value in node.attrib.values()]
        )
        resources = {node.get("name"): node.findtext("value", "")
                     for node in ET.parse(ROOT / "Resources/UiStrings.zh-Hans.resx").findall("data")}
        for key, value in resources.items():
            text = text.replace("{StaticResource " + key + "}", value)
        self.assertIn("收起态的圆角应用图标", text)
        self.assertIn("图标大小", text)
        self.assertNotIn("轨道宽度", text)
        bindings = " ".join(str(node.attrib) for node in page.iter())
        self.assertIn("IndicatorIconSize", bindings)
        self.assertIn("'Minimum': '24'", bindings)
        self.assertIn("'Maximum': '64'", bindings)

    def test_unread_settings_cannot_be_edited(self):
        shell = ET.parse(ROOT / "MainWindow.xaml")
        frame = next(node for node in shell.findall(".//ui:Frame", NS)
                     if node.get(XNAME) == "ContentFrame")
        self.assertEqual(frame.get("IsEnabled"), "{Binding HasLoadedConfig}")

    def test_resources_cover_both_locales_and_user_text(self):
        locales = []
        for file in ("UiStrings.resx", "UiStrings.zh-Hans.resx"):
            rows = ET.parse(ROOT / "Resources" / file).findall("data")
            values = {node.get("name"): node.findtext("value", "") for node in rows}
            self.assertEqual(len(rows), len(values), "duplicate resource identifier")
            self.assertTrue(all(values.values()), "empty resource text")
            locales.append(values)
        english, chinese = locales
        self.assertEqual(english.keys(), chinese.keys())
        for key in english:
            self.assertEqual(re.findall(r"\{\d+(?::[^}]+)?\}", english[key]),
                             re.findall(r"\{\d+(?::[^}]+)?\}", chinese[key]), key)
        for path in [ROOT / "MainWindow.xaml", *sorted((ROOT / "Views").glob("*.xaml"))]:
            for node in ET.parse(path).iter():
                for name, value in node.attrib.items():
                    self.assertIsNone(re.search(r"[\u3400-\u9fff]", value), (path.name, name))
                    resource = re.fullmatch(r"\{StaticResource ([^}]+)\}", value)
                    if resource and resource[1] not in english:
                        # Layout/style resources are defined in App.xaml.
                        self.assertIn(resource[1], (ROOT / "App.xaml").read_text())
        for path in ROOT.rglob("*.cs"):
            if any(part in path.parts for part in ("tests", "obj", "bin")):
                continue
            for key in re.findall(r'Strings\.(?:Get|Format)\("([^"\n]+)"', path.read_text()):
                self.assertIn(key, english, (path.name, key))

    def test_close_waits_for_unregister_before_irreversible_teardown(self):
        source = (ROOT / "MainWindow.xaml.cs").read_text()
        method = source.split("    private async Task CompleteCloseAsync()", 1)[1].split(
            "    private void RestoreAfterFailedClose", 1)[0]
        self.assertLess(method.index("FlushPendingSaveAsync"), method.index("await registrar.DetachSenderWindowAsync()"))
        self.assertLess(method.index("await registrar.DetachSenderWindowAsync()"), method.index("FinalizeCloseState();"))
        self.assertLess(method.index("FinalizeCloseState();"), method.index("_appWindow.Destroy();"))
        terminal = method.split("_appWindow.Destroy();", 1)[1]
        self.assertNotIn("RestoreAfterFailedClose", terminal)
        self.assertIn("_terminalCloseFailure = exception", terminal)
        self.assertNotIn("DetachSenderWindow", source.split("    private void FinalizeCloseState()", 1)[1])

    def test_all_xaml_is_well_formed(self):
        for path in [ROOT / "App.xaml", ROOT / "MainWindow.xaml", *sorted((ROOT / "Views").glob("*.xaml"))]:
            with self.subTest(path=path.name):
                ET.parse(path)

    def test_shell_owns_scroll_and_title(self):
        shell = ET.parse(ROOT / "MainWindow.xaml")
        scrolls = shell.findall(".//ui:ScrollViewer", NS)
        self.assertEqual(len(scrolls), 1)
        names = {node.get(XNAME) for node in scrolls[0].iter()}
        self.assertTrue({"PageTitle", "PageSubtitle", "ContentFrame"} <= names)
        for path in (ROOT / "Views").glob("*Page.xaml"):
            with self.subTest(path=path.name):
                self.assertEqual(ET.parse(path).findall(".//ui:ScrollViewer", NS), [])

    def test_redesign_structure_2026_10_16(self):
        # Top tabs, a status bar that appears only when needed, presets above a
        # collapsed Advanced section, and a running-apps list to add from.
        shell = ET.parse(ROOT / "MainWindow.xaml")
        self.assertEqual(shell.find(".//ui:NavigationView", NS).get("PaneDisplayMode"), "Top")
        status = next(node for node in shell.iter() if node.get(XNAME) == "StatusBar")
        self.assertEqual(status.get("Visibility"), "Collapsed")
        edge = ET.parse(ROOT / "Views/EdgePage.xaml")
        selected = {node.get("SelectedValue") for node in edge.findall(".//ui:ComboBox", NS)}
        self.assertTrue({"{Binding FeelPreset, Mode=TwoWay}", "{Binding MotionPreset, Mode=TwoWay}"} <= selected)
        advanced = next(node for node in edge.iter() if node.get(XNAME) == "AdvancedPanel")
        self.assertEqual(advanced.get("Visibility"), "Collapsed")
        self.assertIn("HoverDelayMs", " ".join(str(node.attrib) for node in advanced.iter()))
        apps = ET.parse(ROOT / "Views/ApplicationsPage.xaml")
        self.assertIn("RunningList", {node.get(XNAME) for node in apps.iter()})
        system = ET.parse(ROOT / "Views/SystemPage.xaml")
        selected = {node.get("SelectedValue") for node in system.findall(".//ui:ComboBox", NS)}
        self.assertTrue({"{Binding RevealHotkeyChoice, Mode=TwoWay}", "{Binding StowHotkeyChoice, Mode=TwoWay}"} <= selected)

    def test_scroll_measurement_is_bounded(self):
        app = ET.parse(ROOT / "App.xaml")
        key = "{http://schemas.microsoft.com/winfx/2006/xaml}Key"
        style = next(node for node in app.findall(".//ui:Style", NS)
                     if node.get(key) == "SettingsPageScrollViewerStyle")
        values = {node.get("Property"): node.get("Value") for node in style}
        self.assertEqual(values["HorizontalScrollBarVisibility"], "Disabled")
        self.assertEqual(values["HorizontalScrollMode"], "Disabled")


if __name__ == "__main__":
    unittest.main()

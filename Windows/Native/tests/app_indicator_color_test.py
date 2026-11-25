"""Compile production config logic with bounded Win32 path/ordinal test doubles.

This is not a Windows SDK build or a test of Windows filesystem normalization.
Run: python3 Windows/Native/tests/app_indicator_color_test.py
"""
from pathlib import Path
import os
import shlex
import subprocess
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]


def function(source, signature):
    start = source.index(signature)
    opening = source.index("{", start)
    depth = 1
    cursor = opening + 1
    while depth:
        depth += (source[cursor] == "{") - (source[cursor] == "}")
        cursor += 1
    return source[start:cursor]


class IndicatorColorTests(unittest.TestCase):
    def test_production_config_and_precedence(self):
        source = (NATIVE / "AppConfig.cpp").read_text()
        header = (NATIVE / "AppConfig.h").read_text().replace("#pragma once", "").replace(
            "#include <windows.h>", "")
        prelude = r'''
#include <algorithm>
#include <cassert>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <cwchar>
#include <cwctype>
#include <limits>
#include <sstream>
#include <string>
using UINT = unsigned int;
using DWORD = unsigned long;
using COLORREF = unsigned long;
constexpr UINT MOD_CONTROL = 2, MOD_ALT = 1, VK_OEM_5 = 220;
constexpr int TRUE = 1, CSTR_EQUAL = 2;
constexpr COLORREF RGB(int r, int g, int b) { return r | (g << 8) | (b << 16); }
int CompareStringOrdinal(const wchar_t* a, int, const wchar_t* b, int, int) {
    while (*a && *b && std::towlower(*a) == std::towlower(*b)) { ++a; ++b; }
    return *a == *b ? CSTR_EQUAL : 1;
}
DWORD GetFullPathNameW(const wchar_t* value, DWORD capacity, wchar_t* output, void*) {
    const auto length = std::wcslen(value);
    if (length >= capacity) return 0;
    std::wcscpy(output, value);
    return static_cast<DWORD>(length);
}
'''
        helpers = source[source.index("constexpr wchar_t kManagedPathSeparator"):
                         source.index("std::wstring ModulePath()")]
        # Encoding and registry/disk adapters require Win32; use the real IPC
        # parser and exact serialization statements for this host-side test.
        helpers = helpers[:helpers.index("std::optional<std::wstring> DecodeUtf8")] + helpers[
            helpers.index("std::optional<std::wstring> NormalizeManagedProcessPath"):]
        methods = "\n".join(function(source, signature) for signature in (
            "AppConfig AppConfig::Defaults()",
            "const wchar_t* AppConfig::AnimationStyleName(",
            "std::optional<ledge::core::AnimationStyle> AppConfig::ParseAnimationStyle(",
            "bool AppConfig::LoadSerialized(",
            "void AppConfig::ResetInteraction()",
            "COLORREF AppConfig::IndicatorColor()",
            "std::optional<COLORREF> AppConfig::ConfiguredIndicatorColor(",
            "bool AppConfig::IsManagedProcessPath(",
            "bool AppConfig::IsKnownAppPath(",
            "bool AppConfig::RememberKnownAppPath(",
        ))
        serialization = source[source.index("    std::wostringstream serialized;"):
                               source.index("    const auto utf8 = EncodeUtf8(serialized.str());")]
        serialization = serialization.replace("AnimationStyleName(", "AppConfig::AnimationStyleName(")
        cases = r'''
int main() {
    using ledge::native::AppConfig;
    AppConfig config;
    assert(config.LoadSerialized(L"version=1\n"
        L"indicatorUsesCustomColor=1\nindicatorCustomColor=#112233\n"
        L"appIndicatorColor=#FF0000|C:\\Apps\\One.exe\n"
        L"appIndicatorColor=#00ff80|c:/apps/ONE.exe\n"
        L"appIndicatorColor=#123456|\\\\server\\share\\应用.exe\n"
        L"appIndicatorColor=#778899|C:\\Apps\\name=two.exe\n"));
    assert(config.appIndicatorColors.size() == 3);
    assert(config.ConfiguredIndicatorColor(L"C:\\APPS\\one.exe") == RGB(0, 255, 128));
    assert(config.ConfiguredIndicatorColor(L"C:\\Other.exe") == RGB(17, 34, 51));
    config.indicatorUsesCustomColor = false;
    assert(!config.ConfiguredIndicatorColor(L"C:\\Other.exe"));
    assert(config.ConfiguredIndicatorColor(L"C:\\Apps\\one.exe") == RGB(0, 255, 128));
    assert(config.ConfiguredIndicatorColor(L"\\\\SERVER\\share\\应用.exe") == RGB(18, 52, 86));
    AppConfig roundtrip;
    assert(roundtrip.LoadSerialized(Serialize(config)));
    assert(roundtrip.appIndicatorColors.size() == 3);
    assert(roundtrip.ConfiguredIndicatorColor(L"C:\\Apps\\name=two.exe") == RGB(119, 136, 153));
    assert(!config.LoadSerialized(L"version=2\n"));
    assert(config.appIndicatorColors.size() == 3); // Failed parse is atomic.
    assert(config.LoadSerialized(L"version=1\n"));
    assert(config.appIndicatorColors.empty()); // Removing last override works.
    assert(config.LoadSerialized(L"version=1\n"
        L"appIndicatorColor=#123456|C:\\ok.exe\n"
        L"appIndicatorColor=#bad|C:\\ok.exe\n"
        L"appIndicatorColor=#GG0000|C:\\bad.exe\n"
        L"appIndicatorColor=#123456|relative.exe\n"
        L"appIndicatorColor=#123456|C:relative.exe\n"
        L"appIndicatorColor=#123456|\\root.exe\n"
        L"appIndicatorColor=#123456|C:\\bad|name.exe\n"
        L"appIndicatorColor=#123456|C:\\bad;name.exe\n"
        L"appIndicatorColor=#123456|\\\\server\n"
        L"appIndicatorColor=#123456\n"
        L"appIndicatorColor=#123456|\n"));
    assert(config.appIndicatorColors.size() == 1);
    assert(config.ConfiguredIndicatorColor(L"C:\\ok.exe") == RGB(18, 52, 86));
    config.appIndicatorColors.push_back({L"C:\\injected|path.exe", L"#123456"});
    config.appIndicatorColors.push_back({L"C:\\bad.exe", L"#bad"});
    config.appIndicatorColors.push_back({L"C:\\OK.exe", L"#010203"});
    assert(roundtrip.LoadSerialized(Serialize(config)));
    assert(roundtrip.appIndicatorColors.size() == 1);
    assert(roundtrip.ConfiguredIndicatorColor(L"C:\\ok.exe") == RGB(1, 2, 3));
    for (const auto* invalid : {
        L"C:\\bad.txt", L"C:\\bad.exe:stream", L"C:\\bad?.exe", L"C:\\bad*.exe",
        L"C:\\bad<.exe", L"C:\\bad>.exe", L"C:\\bad\".exe", L"C:\\bad|.exe",
        L"C:\\folder.\\app.exe", L"C:\\folder \\app.exe", L"C:\\app.exe.",
        L"C:\\app.exe\\", L"\\\\server\\share", L"\\\\server\\share\\",
        L"\\\\?\\C:\\app.exe", L"\\\\.\\C:\\app.exe", L"C:\\bad\x7f.exe",
        L"C:\\bad\x85.exe", L"C:\\bad\t.exe", L"C:\\bad\0.exe"}) {
        AppConfig rejected;
        assert(rejected.LoadSerialized(std::wstring(L"version=1\nappIndicatorColor=#123456|") + invalid));
        assert(rejected.appIndicatorColors.empty());
    }
    assert(config.LoadSerialized(L"version=1\nappIndicatorColor=#aabbcc|C:/Apps/../App.EXE\n"));
    assert(config.appIndicatorColors.size() == 1);
    assert(config.appIndicatorColors[0].processPath == L"C:\\App.EXE");
    assert(config.appIndicatorColors[0].color == L"#AABBCC");
    config.managedProcessPaths = {L"C:\\App.EXE"};
    config.language = L"en";
    config.launchAtLogin = true;
    config.indicatorUsesCustomColor = true;
    config.indicatorCustomColor = L"#123456";
    config.ResetInteraction();
    assert(config.appIndicatorColors.empty());
    assert(!config.ConfiguredIndicatorColor(L"C:\\App.EXE"));
    assert(config.indicatorCustomColor == L"#0A84FF");
    assert(config.managedProcessPaths == std::vector<std::wstring>{L"C:\\App.EXE"});
    assert(config.language == L"en" && config.launchAtLogin);
    assert(roundtrip.LoadSerialized(Serialize(config)));
    assert(roundtrip.appIndicatorColors.empty());

    // knownAppPaths is the record behind "colour an application Ledge stowed
    // explicitly, without opting it into automatic takeover". It is written on
    // the same version=1 lines as everything else.
    AppConfig known;
    assert(known.LoadSerialized(L"version=1\nmanagedProcessPaths=C:\\Apps\\Managed.exe\n"));
    assert(known.knownAppPaths.empty());
    known.knownAppPaths = {L"C:\\Apps\\WeChat.exe", L"\\\\server\\share\\Tool.exe"};
    const std::wstring knownSerialized = Serialize(known);
    assert(knownSerialized.find(L"knownApp=C:\\Apps\\WeChat.exe\n") != std::wstring::npos);
    assert(knownSerialized.find(L"knownApp=\\\\server\\share\\Tool.exe\n") != std::wstring::npos);
    assert(known.IsKnownAppPath(L"c:/apps/WECHAT.exe"));
    assert(!known.IsKnownAppPath(L"C:\\Apps\\Other.exe"));
    // An application only recorded as explicitly stowed is colourable and is
    // still not managed: the colour override must not imply takeover.
    known.appIndicatorColors.push_back({L"C:\\Apps\\WeChat.exe", L"#112233"});
    assert(known.ConfiguredIndicatorColor(L"C:\\Apps\\WeChat.exe") == RGB(17, 34, 51));
    assert(!known.IsManagedProcessPath(L"C:\\Apps\\WeChat.exe"));
    // The companion does not own this key. A payload without it - the shape an
    // older companion sends - must leave the record exactly as it was, and a
    // payload that tries to carry it must not rewrite it either.
    AppConfig knownIpc;
    knownIpc.knownAppPaths = known.knownAppPaths;
    assert(knownIpc.LoadSerialized(Serialize(known)));
    assert(knownIpc.knownAppPaths == known.knownAppPaths);
    assert(knownIpc.LoadSerialized(L"version=1\nknownApp=C:\\Apps\\Injected.exe\n"));
    assert(knownIpc.knownAppPaths == known.knownAppPaths);
    // Recording is what every explicit stow entry point calls: identity is
    // normalized, a repeat is a no-op, and the record stays bounded.
    AppConfig recorder;
    assert(recorder.RememberKnownAppPath(L"C:/Apps/WeChat.exe"));
    assert(!recorder.RememberKnownAppPath(L"c:\\apps\\WECHAT.exe"));
    assert(!recorder.RememberKnownAppPath(L"relative.exe"));
    assert(recorder.knownAppPaths == std::vector<std::wstring>{L"C:\\Apps\\WeChat.exe"});
    for (int index = 0; index < static_cast<int>(ledge::native::kMaxKnownAppPaths) + 5; ++index) {
        assert(recorder.RememberKnownAppPath(L"C:\\Apps\\Extra" + std::to_wstring(index) + L".exe"));
    }
    assert(recorder.knownAppPaths.size() == ledge::native::kMaxKnownAppPaths);
    assert(recorder.knownAppPaths.front() == L"C:\\Apps\\Extra5.exe");
}
'''
        program = (prelude + header + "\nnamespace ledge::native {\nnamespace {\n" +
                   helpers + "\n}\n" + methods +
                   "\nstd::wstring Serialize(AppConfig sanitized) { Clamp(sanitized);\n" +
                   serialization + "return serialized.str();\n}\n}\n" + cases)
        with tempfile.TemporaryDirectory(prefix="ledge-app-color-") as directory:
            cpp = Path(directory) / "test.cpp"
            executable = Path(directory) / "test"
            cpp.write_text(program)
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            arguments = compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                    "-I", str(NATIVE.parent / "Core/include"), str(cpp)]
            subprocess.run(arguments + ["-fsyntax-only"], check=True)
            subprocess.run(arguments + ["-o", str(executable)], check=True)
            subprocess.run([str(executable)], check=True)

    def test_disk_and_render_refresh_wiring(self):
        config = (NATIVE / "AppConfig.cpp").read_text()
        self.assertEqual(config.count('wideKey == L"appIndicatorColor"'), 2)
        # knownApp is read from disk only: the companion must not be able to
        # add or erase a record through an Apply payload.
        self.assertEqual(config.count('wideKey == L"knownApp"'), 1)
        indicator = (NATIVE / "EdgeIndicator.cpp").read_text()
        identity = function(indicator, "void EdgeIndicator::SetAppIdentity(")
        self.assertIn("appImagePath_ = path;", identity)
        self.assertIn("ApplyAppearance(appearanceConfig_);", identity)
        appearance = function(indicator, "void EdgeIndicator::ApplyAppearance(")
        self.assertIn("config.ConfiguredIndicatorColor(appImagePath_)", appearance)
        self.assertIn("usesCustomColor_ = customColor.has_value()", appearance)
        coordinator = (NATIVE / "WindowCoordinator.cpp").read_text()
        self.assertIn("config_.ConfiguredIndicatorColor(movePreviewImagePath_)", coordinator)
        self.assertIn("entry->indicator.ApplyAppearance(config_)", coordinator)


if __name__ == "__main__":
    unittest.main()

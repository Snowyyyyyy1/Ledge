// Standalone Windows tests; no user config, registry writes, or GUI operations.
#include "AppConfig.h"

#include <fstream>
#include <iostream>
#include <stdexcept>

namespace ledge::native {
void Log(const wchar_t*, ...) {}
}

namespace {
void Require(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}

struct TemporaryConfig {
    std::filesystem::path path;
    TemporaryConfig() {
        wchar_t directory[MAX_PATH]{};
        wchar_t filename[MAX_PATH]{};
        Require(GetTempPathW(MAX_PATH, directory) != 0, "GetTempPathW failed");
        Require(GetTempFileNameW(directory, L"ldg", 0, filename) != 0,
                "GetTempFileNameW failed");
        path = filename;
    }
    ~TemporaryConfig() {
        std::error_code error;
        std::filesystem::remove(path, error);
        std::filesystem::remove(path.wstring() + L".tmp", error);
    }
};
}

int main() {
    using ledge::native::AppConfig;
    try {
        TemporaryConfig file;
        // Test repeated entries in a real UTF-8 disk file, not just IPC.
        {
            std::ofstream output(file.path, std::ios::binary | std::ios::trunc);
            output << "version=1\nindicatorUsesCustomColor=1\nindicatorCustomColor=#112233\n"
                      "appIndicatorColor=#ff0000|C:\\Apps\\One.exe\n"
                      "appIndicatorColor=#00ff80|c:/apps/ONE.exe\n"
                      "appIndicatorColor=#123456|\\\\server\\share\\two.exe\n"
                      "appIndicatorColor=#abcdef|C:\\Apps\\name=three.exe\n"
                      "appIndicatorColor=#bad|C:\\Apps\\One.exe\n"
                      "appIndicatorColor=#123456|C:\\bad|name.exe\n"
                      "appIndicatorColor=#123456|relative.exe\n";
            output.close();
            Require(bool(output), "fixture write failed");
        }
        AppConfig config;
        Require(config.Load(file.path), "disk load failed");
        Require(config.indicatorIconSize == 32.0, "missing icon size must use the new default");
        Require(config.updateCheckFrequency == L"weekly", "missing update frequency must default to weekly");
        Require(!config.pinnedWindowOutline, "missing pinned outline must default to off");
        Require(config.appIndicatorColors.size() == 3, "disk validation/deduplication failed");
        Require(config.ConfiguredIndicatorColor(L"C:\\Apps\\one.exe") == RGB(0, 255, 128),
                "application override must beat global, case-insensitively");
        Require(config.ConfiguredIndicatorColor(L"C:\\Other.exe") == RGB(17, 34, 51),
                "global fallback failed");
        config.indicatorUsesCustomColor = false;
        Require(!config.ConfiguredIndicatorColor(L"C:\\Other.exe"), "automatic fallback failed");
        Require(config.ConfiguredIndicatorColor(L"C:\\Apps\\..\\Apps\\One.exe") == RGB(0, 255, 128),
                "Win32 canonical path lookup failed");
        config.appIndicatorColors.push_back({L"C:\\应用\\app.exe", L"#010203"});
        config.indicatorIconSize = 48.0;
        config.updateCheckFrequency = L"everyLaunch";
        config.pinnedWindowOutline = true;
        Require(config.Save(file.path), "save failed");
        AppConfig loaded;
        Require(loaded.Load(file.path), "roundtrip load failed");
        Require(loaded.indicatorIconSize == 48.0, "icon size disk round-trip drifted");
        Require(loaded.updateCheckFrequency == L"everyLaunch", "update frequency disk round-trip drifted");
        Require(loaded.pinnedWindowOutline, "pinned outline disk round-trip drifted");
        Require(loaded.appIndicatorColors.size() == 4, "roundtrip lost entries");
        Require(loaded.ConfiguredIndicatorColor(L"C:\\应用\\app.exe") == RGB(1, 2, 3),
                "UTF-8 roundtrip failed");
        Require(loaded.ConfiguredIndicatorColor(L"\\\\SERVER\\share\\two.exe") == RGB(18, 52, 86),
                "UNC roundtrip failed");
        Require(loaded.ConfiguredIndicatorColor(L"C:\\Apps\\name=three.exe") == RGB(171, 205, 239),
                "equals in executable path lost");

        Require(loaded.LoadSerialized(L"version=1\n"
            L"appIndicatorColor=#102030|C:\\Apps\\one.exe\n"
            L"appIndicatorColor=#405060|c:/APPS/ONE.exe\n"
            L"appIndicatorColor=#123456|C:\\bad|name.exe\n"
            L"appIndicatorColor=#GG0000|C:\\bad.exe\n"
            L"appIndicatorColor=#123456|C:relative.exe\n"
            L"appIndicatorColor=#123456|\\root.exe\n"
            L"appIndicatorColor=#123456|\\\\server\n"
            L"indicatorIconSize=56\n"), "IPC load failed");
        Require(loaded.appIndicatorColors.size() == 1, "IPC validation/deduplication failed");
        Require(loaded.indicatorIconSize == 56.0, "icon size IPC round-trip drifted");
        Require(loaded.updateCheckFrequency == L"everyLaunch", "IPC without the key must keep the current frequency");
        Require(loaded.ConfiguredIndicatorColor(L"C:\\Apps\\One.exe") == RGB(64, 80, 96),
                "IPC last-valid-wins failed");
        // A separate config, so these loads leave `loaded` to the checks below.
        AppConfig frequency;
        Require(frequency.LoadSerialized(L"version=1\nupdateCheckFrequency=hourly\n") &&
                frequency.updateCheckFrequency == L"weekly", "unknown update frequency must fall back to weekly");
        Require(frequency.LoadSerialized(L"version=1\nupdateCheckFrequency=never\n") &&
                frequency.updateCheckFrequency == L"never", "update frequency IPC load failed");
        Require(!loaded.LoadSerialized(L"version=2\n"), "invalid version accepted");
        Require(loaded.appIndicatorColors.size() == 1, "failed IPC mutated config");
        Require(loaded.Save(file.path) && config.Load(file.path), "IPC-to-disk roundtrip failed");
        Require(config.appIndicatorColors.size() == 1, "IPC-to-disk lost override");
        Require(loaded.LoadSerialized(L"version=1\n"), "empty override IPC load failed");
        Require(loaded.appIndicatorColors.empty(), "removing final override failed");
        Require(loaded.Save(file.path) && config.Load(file.path), "empty roundtrip failed");
        Require(config.appIndicatorColors.empty(), "deleted override survived disk save");
        for (const auto* invalid : {
            L"C:\\bad.txt", L"C:\\bad.exe:stream", L"C:\\bad?.exe", L"C:\\bad*.exe",
            L"C:\\bad<.exe", L"C:\\bad>.exe", L"C:\\bad\".exe", L"C:\\bad|.exe",
            L"C:\\folder.\\app.exe", L"C:\\folder \\app.exe", L"C:\\app.exe.",
            L"C:\\app.exe\\", L"\\\\server\\share", L"\\\\server\\share\\",
            L"\\\\?\\C:\\app.exe", L"\\\\.\\C:\\app.exe", L"C:\\bad\x7f.exe",
            L"C:\\bad\x85.exe", L"C:\\bad\t.exe"}) {
            AppConfig rejected;
            Require(rejected.LoadSerialized(std::wstring(L"version=1\nappIndicatorColor=#123456|") + invalid),
                    "strict rejection fixture parse failed");
            Require(rejected.appIndicatorColors.empty(), "invalid override accepted");
            rejected.appIndicatorColors.push_back({invalid, L"#123456"});
            Require(rejected.Save(file.path) && config.Load(file.path), "sanitized save/load failed");
            Require(config.appIndicatorColors.empty(), "invalid override survived save");
        }
        Require(config.LoadSerialized(L"version=1\n"
            L"indicatorUsesCustomColor=1\nindicatorCustomColor=#123456\n"
            L"appIndicatorColor=#ABCDEF|C:\\Apps\\one.exe\n"), "reset fixture load failed");
        config.managedProcessPaths = {L"C:\\Apps\\one.exe"};
        config.language = L"en";
        config.launchAtLogin = true;
        config.updateCheckFrequency = L"never";
        config.indicatorIconSize = 60.0;
        config.pinnedWindowOutline = true;
        config.ResetInteraction();
        Require(config.indicatorIconSize == 32.0, "reset did not restore icon size");
        Require(!config.pinnedWindowOutline, "reset did not turn the pinned outline off");
        Require(config.appIndicatorColors.empty(), "reset retained application colors");
        Require(!config.ConfiguredIndicatorColor(L"C:\\Apps\\one.exe"), "reset did not restore automatic color");
        Require(config.indicatorCustomColor == L"#0A84FF", "reset retained global custom color");
        Require(config.managedProcessPaths == std::vector<std::wstring>{L"C:\\Apps\\one.exe"},
                "reset removed managed applications");
        Require(config.language == L"en" && config.launchAtLogin &&
                config.updateCheckFrequency == L"never", "reset changed general settings");
        Require(config.Save(file.path) && loaded.Load(file.path), "reset roundtrip failed");
        Require(loaded.appIndicatorColors.empty(), "reset overrides survived save/load");
        Require(!loaded.ConfiguredIndicatorColor(L"C:\\Apps\\one.exe"), "reset color survived save/load");

        // knownAppPaths is the native-owned record of explicit stows: it must
        // survive a disk roundtrip, stay out of managedProcessPaths, and never
        // be rewritten by a settings payload from the companion.
        loaded.knownAppPaths = {L"C:\\Apps\\Stowed.exe", L"\\\\server\\share\\Tool.exe"};
        Require(loaded.RememberKnownAppPath(L"C:/Apps/STOWED.exe") == false,
                "recording an already-known application must be a no-op");
        Require(loaded.Save(file.path) && config.Load(file.path), "known app roundtrip failed");
        Require(config.knownAppPaths == loaded.knownAppPaths, "disk roundtrip lost known applications");
        Require(config.IsKnownAppPath(L"c:/apps/stowed.exe"), "known application identity is not case-insensitive");
        Require(!config.IsManagedProcessPath(L"C:\\Apps\\Stowed.exe"),
                "recording a known application must not make it managed");
        Require(config.LoadSerialized(L"version=1\n"
            L"managedProcessPaths=C:\\Apps\\only.exe\n"), "known app IPC fixture failed");
        Require(config.knownAppPaths == loaded.knownAppPaths,
                "a settings payload without knownApp must not erase the record");
        Require(config.LoadSerialized(L"version=1\n"
            L"knownApp=C:\\Apps\\Injected.exe\n"), "injected known app IPC fixture failed");
        Require(config.knownAppPaths == loaded.knownAppPaths,
                "the companion must not be able to rewrite the known application record");
        std::cout << "Native AppConfig disk/IPC roundtrip tests passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}

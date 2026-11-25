"""Run extracted production App transactions with deterministic side-effect faults.

This portable harness is not a Windows integration/registry test.
"""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]


def method(source, name):
    start = source.rfind('\n', 0, source.index('App::' + name + '(')) + 1
    return source[start:source.index('\n}', start) + 2]


HARNESS = r'''
#include <algorithm>
#include <cassert>
#include <string>
#include <utility>
#include <vector>
namespace settings_protocol {
enum class SettingsApplyResult { applied, appliedHotkeysUnavailable,
    appliedLaunchAtLoginUnavailable, rejectedNotReady, rejectedHotkeyConflict,
    rejectedHotkeyRegistration, rejectedLaunchAtLogin, rejectedConfigSave };
}
namespace strings {
enum class Language { english };
enum class TrayLabel { configRollbackIncomplete };
inline const wchar_t* TrayText(TrayLabel, Language) { return L"config rollback incomplete"; }
}
bool saveOK = true, login = false, loginWriteOK = true;
bool IsLaunchAtLoginEnabled() { return login; }
bool SetLaunchAtLoginEnabled(bool value) { if (loginWriteOK) login = value; return loginWriteOK; }
template<class... T> void Log(const wchar_t*, T...) {}
enum class UpdateCheckFrequency { never, everyLaunch, weekly };
UpdateCheckFrequency ToUpdateCheckFrequency(const std::wstring& v) {
    return v == L"never" ? UpdateCheckFrequency::never : UpdateCheckFrequency::weekly;
}
struct Update {
    static inline std::vector<UpdateCheckFrequency> applied;
    static void SetCheckFrequency(UpdateCheckFrequency f) { applied.push_back(f); }
};
struct AppConfig {
    bool launchAtLogin = false;
    std::wstring updateCheckFrequency = L"weekly";
    int hotkey = 1;
    std::vector<std::wstring> knownAppPaths;
    bool IsManagedProcessPath(const std::wstring&) const { return false; }
    bool IsKnownAppPath(const std::wstring& p) const {
        return std::find(knownAppPaths.begin(), knownAppPaths.end(), p) != knownAppPaths.end();
    }
    bool RememberKnownAppPath(const std::wstring& p) {
        if (IsKnownAppPath(p)) return false;
        knownAppPaths.push_back(p); return true;
    }
    bool Save(const std::wstring&) const { return saveOK; }
};
bool SameHotkeyConfiguration(const AppConfig& a, const AppConfig& b) { return a.hotkey == b.hotkey; }
bool HotkeysConflict(const AppConfig&) { return false; }
bool HotkeysRequested(const AppConfig& a) { return a.hotkey != 0; }
struct Entry { bool temporary = true; std::wstring imagePath = L"C:\\Probe.exe"; };
struct Windows {
    std::vector<Entry> StowedEntries() const { return {Entry{}}; }
    void ApplyConfig() {}
};
struct App {
    bool configLoaded_ = true, hotkeysActive_ = true;
    AppConfig config_, committedConfig_;
    std::wstring configPath_ = L"config.ini", trayNotice_;
    Windows windows_;
    int registrations = 0;
    bool registerOK = true;
    bool RegisterConfiguredHotkeys(const AppConfig&) { ++registrations; return registerOK; }
    strings::Language DialogLanguage() const noexcept { return strings::Language::english; }
    void RefreshTrayPresentation() {}
    settings_protocol::SettingsApplyResult ApplyConfig(const AppConfig&);
    void RecordTemporaryStowedApps();
};
'''


class TransactionTests(unittest.TestCase):
    def run_case(self, main):
        source = (NATIVE / 'App.cpp').read_text()
        code = HARNESS + method(source, 'ApplyConfig') + '\n' + method(source, 'RecordTemporaryStowedApps')
        with tempfile.TemporaryDirectory(prefix='ledge-config-transaction-') as directory:
            cpp = Path(directory) / 'test.cpp'
            binary = Path(directory) / 'test'
            cpp.write_text(code + '\nint main() {\n' + main + '\n}\n')
            subprocess.run(shlex.split(os.environ.get('CXX', 'c++')) +
                           ['-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_saved_stow_record_survives_failed_settings_apply(self):
        self.run_case(r'''
App app;
app.RecordTemporaryStowedApps();
assert(app.config_.knownAppPaths.size() == 1);
saveOK = false;
auto candidate = app.config_;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::rejectedConfigSave);
assert(app.config_.knownAppPaths.size() == 1);
assert(app.committedConfig_.knownAppPaths == app.config_.knownAppPaths);
''')

    def test_unrelated_save_failure_does_not_release_live_hotkeys(self):
        self.run_case(r'''
App app;
saveOK = false; app.registerOK = false;
auto candidate = app.config_;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::rejectedConfigSave);
assert(app.registrations == 0);
assert(app.hotkeysActive_);
''')

    def test_changed_hotkeys_still_roll_back_on_save_failure(self):
        self.run_case(r'''
App app;
saveOK = false;
auto candidate = app.config_; candidate.hotkey = 2;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::rejectedConfigSave);
assert(app.registrations == 2);
assert(app.config_.hotkey == 1);
''')

    def test_login_failure_does_not_disturb_unchanged_hotkeys(self):
        self.run_case(r'''
App app;
loginWriteOK = false; app.registerOK = false;
auto candidate = app.config_; candidate.launchAtLogin = true;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::rejectedLaunchAtLogin);
assert(app.registrations == 0);
assert(app.hotkeysActive_);
assert(!app.config_.launchAtLogin);
''')

    def test_failed_hotkey_registration_attempts_previous_pair(self):
        self.run_case(r'''
App app; app.registerOK = false;
auto candidate = app.config_; candidate.hotkey = 2;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::rejectedHotkeyRegistration);
assert(app.registrations == 2);
assert(!app.hotkeysActive_);
assert(app.config_.hotkey == 1);
''')

    def test_update_frequency_reaches_the_updater_only_after_commit(self):
        self.run_case(r'''
App app;
auto candidate = app.config_; candidate.updateCheckFrequency = L"never";
saveOK = false;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::rejectedConfigSave);
assert(Update::applied.empty());
saveOK = true;
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::applied);
assert(Update::applied.size() == 1 && Update::applied[0] == UpdateCheckFrequency::never);
assert(app.ApplyConfig(candidate) == settings_protocol::SettingsApplyResult::applied);
assert(Update::applied.size() == 1);
''')

    def test_failed_stow_record_save_does_not_commit_metadata(self):
        self.run_case(r'''
App app; saveOK = false;
app.RecordTemporaryStowedApps();
assert(app.config_.knownAppPaths.empty());
assert(app.committedConfig_.knownAppPaths.empty());
''')

if __name__ == '__main__':
    unittest.main()

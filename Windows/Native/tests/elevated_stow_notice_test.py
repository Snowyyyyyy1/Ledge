"""A refused stow hotkey on an elevated window explains itself.

UIPI blocks a medium-integrity Ledge from tagging or moving an elevated window,
so the stow fails. Before this the hotkey looked dead. This compiles the real
integrity probe against Win32 doubles and checks that the hotkey's failure
branch, and only that branch, sets the tray notice. Whether the token query
crosses the elevation boundary was measured in a Windows 11 ARM64 VM.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]
SOURCE = (NATIVE / "App.cpp").read_text(encoding="utf-8")


def function(signature):
    start = SOURCE.index(signature)
    opening = SOURCE.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (SOURCE[end] == "{") - (SOURCE[end] == "}")
        end += 1
    return SOURCE[start:end]


HARNESS = r'''
#include <cassert>
#include <cstddef>
#include <optional>
using DWORD = unsigned long; using BOOL = int; using BYTE = unsigned char; using UCHAR = unsigned char;
using HANDLE = void*; using HWND = void*; using PSID = void*;
constexpr BOOL FALSE = 0;
constexpr DWORD TOKEN_QUERY = 8, PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
constexpr std::size_t SECURITY_MAX_SID_SIZE = 68;
enum { TokenIntegrityLevel = 25 };
struct SID_AND_ATTRIBUTES { PSID Sid; DWORD Attributes; };
struct TOKEN_MANDATORY_LABEL { SID_AND_ATTRIBUTES Label; };
struct FakeSid { UCHAR count; DWORD rids[2]; };
static FakeSid ourSid{1, {0x2000}}, theirSid{1, {0x3000}};
static HANDLE const self = reinterpret_cast<HANDLE>(1), target = reinterpret_cast<HANDLE>(2);
static bool tokenDenied = false, processDenied = false;
static int closed = 0;
HANDLE GetCurrentProcess() { return self; }
DWORD GetWindowThreadProcessId(HWND, DWORD* pid) { *pid = 42; return 7; }
HANDLE OpenProcess(DWORD, BOOL, DWORD) { return processDenied ? nullptr : target; }
BOOL OpenProcessToken(HANDLE process, DWORD, HANDLE* token) {
    if (process == target && tokenDenied) return 0;
    *token = process; return 1;
}
BOOL GetTokenInformation(HANDLE token, int, void* buffer, DWORD, DWORD*) {
    static_cast<TOKEN_MANDATORY_LABEL*>(buffer)->Label.Sid = token == self ? &ourSid : &theirSid;
    return 1;
}
UCHAR* GetSidSubAuthorityCount(PSID sid) { return &static_cast<FakeSid*>(sid)->count; }
DWORD* GetSidSubAuthority(PSID sid, DWORD index) { return &static_cast<FakeSid*>(sid)->rids[index]; }
BOOL CloseHandle(HANDLE) { ++closed; return 1; }
// PRODUCTION
int main() {
    HWND window = reinterpret_cast<HWND>(9);
    assert(RunsAboveOurIntegrity(window));                 // High over Medium
    theirSid.rids[0] = 0x2000; assert(!RunsAboveOurIntegrity(window));  // same level
    theirSid.rids[0] = 0x1000; assert(!RunsAboveOurIntegrity(window));  // Low
    theirSid.rids[0] = 0x3000;
    tokenDenied = true; assert(!RunsAboveOurIntegrity(window));         // unknown is not higher
    tokenDenied = false; processDenied = true; assert(!RunsAboveOurIntegrity(window));
    return 0;
}
'''


class ElevatedStowNoticeTests(unittest.TestCase):
    def test_integrity_probe_compares_against_our_own_level(self):
        compiler = shutil.which("clang++") or shutil.which("g++")
        self.assertIsNotNone(compiler, "A C++ compiler is required")
        production = "\n".join(function(signature) for signature in (
            "std::optional<DWORD> IntegrityLevel(HANDLE process) noexcept",
            "bool RunsAboveOurIntegrity(HWND window) noexcept",
        ))
        with tempfile.TemporaryDirectory(prefix="ledge-elevated-notice-") as directory:
            source = Path(directory) / "test.cpp"
            source.write_text(HARNESS.replace("// PRODUCTION", production))
            binary = Path(directory) / "test"
            subprocess.run([compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror",
                            "-Wno-unused-parameter", str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_only_a_refused_stow_hotkey_sets_the_notice(self):
        hotkey = SOURCE[SOURCE.index("wParam == kStowHotkeyId"):SOURCE.index("RefreshTrayPresentation();", SOURCE.index("wParam == kStowHotkeyId"))]
        success, refused = hotkey.split("} else if (RunsAboveOurIntegrity(foreground)) {")
        self.assertIn("windows_.StowForeground(foreground)", success)
        # A success clears only this notice, never an unrelated one.
        self.assertIn("if (trayNotice_ == elevatedNotice) trayNotice_.clear();", success)
        self.assertIn("TrayLabel::elevatedWindowNotStowed", success)
        self.assertIn("trayNotice_ = elevatedNotice;", refused)
        self.assertIn("MessageBeep(", refused)
        self.assertEqual(len(re.findall(r"elevatedWindowNotStowed", SOURCE)), 1)


if __name__ == "__main__":
    unittest.main()

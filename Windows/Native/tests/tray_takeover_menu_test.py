#!/usr/bin/env python3
"""Portable tray-picker contracts; not a real Win32 menu/focus acceptance test.

Like app_taskbar_input_test.py, behavior checks compile extracted production
code with small doubles. Extraction ignores braces in comments and literals,
so nested lambdas/conditionals cannot silently truncate the tested block.
"""
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]
TOKENS = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|[{}]', re.S)


def block(source, marker):
    """Return a uniquely anchored C++ brace block, including its braces."""
    if source.count(marker) != 1:
        raise AssertionError(f"Expected exactly one source anchor: {marker}")
    offset = source.index(marker) + len(marker)
    start = None
    depth = 0
    for token in TOKENS.finditer(source, offset):
        if token.group() == '{':
            if start is None:
                start = token.start()
            depth += 1
        elif token.group() == '}' and start is not None:
            depth -= 1
            if depth == 0:
                return source[start:token.end()]
    raise AssertionError(f"Unclosed source block: {marker}")


def compile_and_run(code):
    with tempfile.TemporaryDirectory(prefix='ledge-tray-takeover-') as directory:
        cpp = Path(directory) / 'test.cpp'
        binary = Path(directory) / 'test'
        cpp.write_text(code, encoding='utf-8')
        subprocess.run(shlex.split(os.environ.get('CXX', 'c++')) +
                       ['-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp),
                        '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True)


class TrayTakeoverMenuTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = (NATIVE / 'App.cpp').read_text(encoding='utf-8')
        cls.header = (NATIVE / 'App.h').read_text(encoding='utf-8')

    def test_extraction_handles_nested_blocks_comments_and_literals(self):
        source = 'void f() { /* } */ auto f = [] { return "}"; }; // }\n f(); } void g() {}'
        self.assertEqual(block(source, 'void f()'), source[9:source.index(' void g')])
        with self.assertRaises(AssertionError):
            block('void f() {} void f() {}', 'void f()')
        with self.assertRaises(AssertionError):
            block('void f() {', 'void f()')

    def test_candidate_snapshot_retains_full_identity_and_safe_label(self):
        candidate = block(self.header, 'struct TrayTakeoverCandidate')
        self.assertIn('core::ForegroundTarget identity', candidate)
        self.assertIn('std::wstring label', candidate)
        capture = block(self.source, 'App::CaptureTrayTakeoverCandidates(')
        for expected in ('EnumWindows', 'CaptureTrayTakeoverTarget(window)',
                         'CaptureWindowProcessIdentity(window)',
                         '.stem()', 'MenuWindowTitle('):
            self.assertIn(expected, capture)
        self.assertNotIn('DwmGetWindowAttribute(', capture)
        self.assertNotIn('GetForegroundWindow(', capture)

    def test_menu_renders_local_snapshot_before_tracking(self):
        menu = block(self.source, 'App::ShowTrayMenu(')
        self.assertTrue(re.search(r'kFirstWindowTakeoverCommand\s*=\s*41000\b', self.source),
                        'Takeover commands must start at 41000')
        self.assertRegex(menu, r'const auto takeoverCandidates\s*=\s*CaptureTrayTakeoverCandidates\(\)')
        self.assertIn('tr(strings::TrayLabel::takeOverWindow)', menu)
        picker = menu[menu.index('const auto takeoverCandidates'):menu.index('const auto stowedEntries')]
        self.assertNotIn('CreatePopupMenu', picker)
        self.assertNotIn('MF_POPUP', picker)
        self.assertIn('AppendMenuW(menu, MF_STRING,', picker)
        self.assertIn('takeoverCandidates[index].label', menu)
        self.assertLess(menu.index('CaptureTrayTakeoverCandidates()'), menu.index('TrackPopupMenu('))
        self.assertRegex(menu, r'kFirstWindowTakeoverCommand\s*\+')
        self.assertEqual(menu.count('CaptureTrayTakeoverCandidates()'), 1)

    def test_flyout_offers_the_same_snapshot_as_a_submenu(self):
        menu = block(self.source, 'App::ShowTrayMenu(')
        flyout = block(menu, 'if (flyout)')
        self.assertIn('HMENU takeoverMenu = CreatePopupMenu()', flyout)
        self.assertIn('takeoverCandidates[index].label', flyout)
        self.assertRegex(flyout, r'AppendMenuW\(takeoverMenu,\s*MF_STRING,\s*'
                                 r'kFirstWindowTakeoverCommand\s*\+')
        self.assertRegex(flyout, r'model\.actions\.push_back\(\{[^;]*takeoverMenu\}\)')
        self.assertLess(flyout.index('takeoverMenu'), flyout.index('TrayFlyout::Run('))
        self.assertIn('DestroyMenu(takeoverMenu)', flyout)
        self.assertNotIn('CaptureTrayTakeoverCandidates(', flyout)
        # The flyout returns these ids through the same dispatch as the menu.
        self.assertLess(flyout.index('TrayFlyout::Run('), menu.index('command >= kFirstWindowTakeoverCommand'))

    def test_picker_dispatch_is_bounded_and_never_retargets_foreground(self):
        menu = block(self.source, 'App::ShowTrayMenu(')
        self.assertRegex(menu, r'command\s*>=\s*kFirstWindowTakeoverCommand\s*&&\s*'
                              r'command\s*-\s*kFirstWindowTakeoverCommand\s*<\s*takeoverCandidates.size\(\)')
        dispatch = block(menu, 'command >= kFirstWindowTakeoverCommand')
        self.assertRegex(dispatch, r'takeoverCandidates\[command\s*-\s*kFirstWindowTakeoverCommand\]')
        self.assertIn('candidate.identity.window', dispatch)
        self.assertRegex(dispatch, r'CaptureTrayTakeoverTarget\(target\)\s*!=\s*candidate.identity')
        self.assertIn('windows_.StowForeground(target)', dispatch)
        # GetForegroundWindow is allowed for focus-handoff bookkeeping only;
        # the compiled dispatch asserts that stowing still receives the snapshot HWND.
        for forbidden in ('ToggleForeground(', 'lastUsableForeground_',
                          'trayForeground', 'CaptureTrayTakeoverCandidates(',
                          'CaptureUsableForeground(', 'DwmGetWindowAttribute('):
            self.assertNotIn(forbidden, dispatch)


    def test_shared_gate_and_snapshot_dispatch_behavior(self):
        gate = block(self.source, 'App::CaptureTrayTakeoverTarget(')
        menu = block(self.source, 'App::ShowTrayMenu(')
        marker = 'command >= kFirstWindowTakeoverCommand'
        start = menu.index(marker)
        dispatch = 'if (' + menu[start:menu.index('{', start)] + block(menu, marker)
        identity_header = (NATIVE.parent / 'Core/include/ledge/foreground_target.hpp').as_posix()
        code = '#include "' + identity_header + '"\n' + r"""
#include <cassert>
#include <string>
#include <vector>
using namespace ledge;
using HWND = void*;
using DWORD = unsigned long;
using UINT = unsigned;
constexpr UINT kFirstWindowTakeoverCommand = 41000;
constexpr int DWMWA_CLOAKED = 14;
constexpr bool FAILED(int result) { return result < 0; }
HWND selected = reinterpret_cast<HWND>(17);
HWND foreground = reinterpret_cast<HWND>(99);
DWORD cloak = 0;
int dwmResult = 0, dwmCalls = 0, captureCalls = 0;
int DwmGetWindowAttribute(HWND window, int attribute, void* output, std::size_t size) {
    assert(window == selected && attribute == DWMWA_CLOAKED && size == sizeof(DWORD));
    ++dwmCalls;
    *static_cast<DWORD*>(output) = cloak;
    return dwmResult;
}
HWND GetForegroundWindow() { return foreground; }
template<class... Args> void Log(const wchar_t*, Args...) {}
namespace strings { enum class TrayLabel { takeoverTargetChanged, takeoverFailed }; }
struct App {
    static const wchar_t* tr(strings::TrayLabel) { return L"notice"; }
    struct TrayTakeoverCandidate { core::ForegroundTarget identity; std::wstring label; };
    struct Windows {
        unsigned token = 0;
        int attempts = 0;
        bool succeeds = true;
        unsigned EventToken(HWND window) const { assert(window == selected); return token; }
        bool StowForeground(HWND window) { assert(window == selected); ++attempts; return succeeds; }
    } windows_;
    std::optional<core::ForegroundTarget> live = core::ForegroundTarget{17, 2, 3, 4};
    std::wstring trayNotice_;
    HWND messageWindow_ = reinterpret_cast<HWND>(100);
    int invalidations = 0, recorded = 0;
    void InvalidateTaskbarTargets() { ++invalidations; }
    void RecordTemporaryStowedApps() { ++recorded; }
    std::optional<core::ForegroundTarget> CaptureUsableForeground(HWND window) const {
        assert(window == selected); ++captureCalls; return live;
    }
    std::optional<core::ForegroundTarget> CaptureTrayTakeoverTarget(HWND window) const;
    void Dispatch(UINT command, const std::vector<TrayTakeoverCandidate>& takeoverCandidates) {
        [[maybe_unused]] bool commandTookForegroundOwnership = false;
""" + dispatch + r"""
    }
};
std::optional<core::ForegroundTarget> App::CaptureTrayTakeoverTarget(HWND window) const
""" + gate + r"""
int main() {
    App app;
    const std::vector<App::TrayTakeoverCandidate> snapshot{{*app.live, L"same title"}};
    assert(app.CaptureTrayTakeoverTarget(selected) == app.live);
    app.windows_.token = 7;
    dwmCalls = captureCalls = 0;
    assert(!app.CaptureTrayTakeoverTarget(selected));
    assert(dwmCalls == 0 && captureCalls == 0);
    app.windows_.token = 0;
    for (DWORD value : {1UL, 2UL, 4UL}) {
        cloak = value;
        assert(!app.CaptureTrayTakeoverTarget(selected));
    }
    cloak = 0; dwmResult = -1;
    assert(!app.CaptureTrayTakeoverTarget(selected));
    assert(captureCalls == 0);
    dwmResult = 0;
    // Reused HWND/PID and a destroyed/recreated window must all fail closed.
    for (int changed = 0; changed < 7; ++changed) {
        app.live = snapshot[0].identity;
        if (changed == 0) app.live.reset();
        if (changed == 1) ++app.live->processId;
        if (changed == 2) ++app.live->processCreationTime;
        if (changed == 3) ++app.live->destroyGeneration;
        app.windows_.token = changed == 4 ? 7 : 0;
        cloak = changed == 5 ? 1 : 0;
        dwmResult = changed == 6 ? -1 : 0;
        app.Dispatch(41000, snapshot);
        assert(app.windows_.attempts == 0 && app.invalidations == 0);
    }
    app.live = snapshot[0].identity;
    app.windows_.token = 0; cloak = 0; dwmResult = 0;
    for (UINT invalid : {0U, 40999U, 41001U, 0xffffffffU}) app.Dispatch(invalid, snapshot);
    app.Dispatch(41000, {});
    assert(app.windows_.attempts == 0);
    // Same labels cannot select the wrong identity: command index 1 targets 17,
    // while foreground and the first snapshot entry refer to different HWNDs.
    const std::vector<App::TrayTakeoverCandidate> duplicates{
        {{18, 5, 6, 7}, L"same title"}, snapshot[0]};
    app.Dispatch(41001, duplicates);
    assert(app.windows_.attempts == 1 && app.invalidations == 1 && app.recorded == 1);
    app.windows_.succeeds = false;
    app.Dispatch(41000, snapshot);
    assert(app.windows_.attempts == 2 && app.invalidations == 1 && app.recorded == 1);
}
"""
        compile_and_run(code)

    def test_menu_label_escapes_accelerators_and_control_characters(self):
        helper = block(self.source, 'std::wstring MenuWindowTitle(')
        compile_and_run('#include <cassert>\n#include <string>\n'
                        'std::wstring MenuWindowTitle(std::wstring title) ' + helper + r'''
int main() {
    assert(MenuWindowTitle(L"App & title") == L"App && title");
    assert(MenuWindowTitle(L"A\r\n\tB") == L"A   B");
    assert(MenuWindowTitle(L"").empty());
    assert(MenuWindowTitle(std::wstring(100, L'x')) == std::wstring(61, L'x') + L"...");
}
''')


if __name__ == '__main__':
    unittest.main(verbosity=2)

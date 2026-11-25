"""Portable production-method tests; not a physical taskbar/Win32 test."""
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
#include <cassert>
#include <cstdint>
struct POINT { long x = 0, y = 0; };
struct RECT { long left, top, right, bottom; };
using HMONITOR = int;
using LONG = long;
constexpr int MONITOR_DEFAULTTONULL = 0, FALSE = 0;
constexpr int kTaskbarClickRetryTimerId = 9;
inline constexpr long kTaskbarBandMargin = 8;
struct MONITORINFO { unsigned long cbSize; RECT rcMonitor{}, rcWork{}; };
POINT cursor{500, 980};
RECT monitor{0, 0, 1920, 1080}, work{0, 0, 1920, 1080};
bool cursorOK = true;
bool GetCursorPos(POINT* p) { *p = cursor; return cursorOK; }
int MonitorFromPoint(POINT, int) { return 1; }
bool GetMonitorInfoW(int, MONITORINFO* p) { p->rcMonitor = monitor; p->rcWork = work; return true; }
void InflateRect(RECT* r, int x, int y) { r->left -= x; r->right += x; r->top -= y; r->bottom += y; }
bool PtInRect(const RECT* r, POINT p) { return p.x >= r->left && p.x < r->right && p.y >= r->top && p.y < r->bottom; }
int killed = 0;
void KillTimer(int, int) { ++killed; }
struct App {
    bool taskbarClickRetryTimerRegistered_ = true, taskbarSwallowUp_ = true;
    int messageWindow_ = 1;
    std::uint64_t taskbarInputSequence_ = 4, taskbarCensusGeneration_ = 0;
    bool taskbarTargetsDirty_ = true;
    struct Targets { bool present = true; void reset() { present = false; } } taskbarTargets_;
    struct Click { POINT downPoint{}, point{}; int hit = 0, session = 0; } taskbarClick_;
    struct Intent { bool armed = true; void Clear() { armed = false; } } taskbarToggleIntent_;
    struct Cache { bool inBounds = false; bool InTaskbarBounds(POINT) const { return inBounds; } } taskbarCache_;
    void ClearTaskbarIntent() noexcept;
    bool PointerInTaskbarBand(long margin) const;
    void InvalidateTaskbarTargets(bool preserveCompletedClick = false) noexcept;
};
'''


class TaskbarInputTests(unittest.TestCase):
    def run_case(self, body):
        source = (NATIVE / 'App.cpp').read_text()
        code = HARNESS + method(source, 'ClearTaskbarIntent') + '\n' + method(source, 'PointerInTaskbarBand') + '\n' + method(source, 'InvalidateTaskbarTargets')
        with tempfile.TemporaryDirectory(prefix='ledge-taskbar-input-') as directory:
            cpp = Path(directory) / 'test.cpp'; binary = Path(directory) / 'test'
            cpp.write_text(code + '\nint main() {\n' + body + '\n}\n')
            subprocess.run(shlex.split(os.environ.get('CXX', 'c++')) +
                           ['-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_invalidation_preserves_replay_origin_but_not_authorization(self):
        self.run_case('''
App app; app.taskbarClick_.downPoint = {700, 1000};
app.taskbarClick_.hit = 1; app.taskbarClick_.session = 7;
app.ClearTaskbarIntent(); app.ClearTaskbarIntent();
assert(app.taskbarClick_.downPoint.x == 700 && app.taskbarClick_.downPoint.y == 1000);
assert(!app.taskbarClick_.hit && !app.taskbarClick_.session);
assert(!app.taskbarToggleIntent_.armed && app.taskbarSwallowUp_);
assert(app.taskbarInputSequence_ == 6 && killed == 1);
''')

    def test_without_swallowed_down_clear_resets_everything(self):
        self.run_case('''
App app; app.taskbarSwallowUp_ = false; app.taskbarClick_.downPoint = {700, 1000};
app.ClearTaskbarIntent();
assert(app.taskbarClick_.downPoint.x == 0 && app.taskbarClick_.downPoint.y == 0);
''')

    def test_census_event_after_up_keeps_click_for_guarded_dispatch(self):
        self.run_case('''
App app; app.taskbarSwallowUp_ = false;
app.taskbarClick_.hit = 1; app.taskbarClick_.downPoint = {700, 1000};
app.InvalidateTaskbarTargets(true);
assert(!app.taskbarTargets_.present && app.taskbarCensusGeneration_ == 1);
assert(app.taskbarClick_.hit == 1 && app.taskbarInputSequence_ == 4);
assert(app.taskbarClickRetryTimerRegistered_ && killed == 0);
''')

    def test_hard_boundary_cancels_completed_click(self):
        self.run_case('''App app; app.taskbarSwallowUp_ = false;
app.taskbarClick_.hit = 1;
app.InvalidateTaskbarTargets();
assert(!app.taskbarClick_.hit && app.taskbarInputSequence_ == 5);
assert(!app.taskbarClickRetryTimerRegistered_ && killed == 1);
''')

    def test_revealed_autohide_taskbar_is_not_rejected_by_work_area(self):
        self.run_case('''
App app; app.taskbarCache_.inBounds = true;
assert(app.PointerInTaskbarBand(kTaskbarBandMargin)); // rcWork == rcMonitor, pointer >8px from edge.
app.taskbarCache_.inBounds = false;
assert(!app.PointerInTaskbarBand(kTaskbarBandMargin)); // Empty desktop still avoids census.
cursor = {500, 1079};
assert(app.PointerInTaskbarBand(kTaskbarBandMargin)); // Edge approach warms the census.
work.bottom = 1000; cursor = {500, 1040};
assert(app.PointerInTaskbarBand(kTaskbarBandMargin)); // Non-auto-hidden taskbar remains supported.
cursor = {500, 820}; // 180px above the bar: the scan approach zone, not the census band.
assert(!app.PointerInTaskbarBand(kTaskbarBandMargin));
assert(app.PointerInTaskbarBand(200));
cursorOK = false;
assert(!app.PointerInTaskbarBand(kTaskbarBandMargin));
''')

if __name__ == '__main__':
    unittest.main()

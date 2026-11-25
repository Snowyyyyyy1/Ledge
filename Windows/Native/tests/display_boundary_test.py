"""Behavioral regression for the display-boundary decision and settling deadline.

Compiles production topology capture, probe and message-case bodies, the
DisplayBoundary helpers and WindowController::BeginGeometrySettling with
portable stubs. This covers message decisions and deadline updates without
claiming Windows GUI or physical-topology acceptance.
"""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from controller_source import controller_source

NATIVE = Path(__file__).resolve().parents[1]


def function(source, signature):
    start = source.index(signature)
    opening = source.index('{', start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def function_body(source, signature):
    text = function(source, signature)
    return text[text.index('{') + 1:text.rindex('}')]


class DisplayBoundaryTests(unittest.TestCase):
    def test_production_decision_and_deadline(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        controller = controller_source()
        settle_body = function_body(controller, 'void WindowController::BeginGeometrySettling(')
        code = r'''
#include <cassert>
#include <cstddef>
#include <optional>
#include <vector>
#include "DisplayBoundary.h"

using ULONGLONG = unsigned long long;
using namespace ledge::native;

unsigned long long g_now = 0;
ULONGLONG GetTickCount64() { return g_now; }

// Real production body, extracted from WindowController.cpp.
struct WindowController {
    ULONGLONG geometrySettlingUntil_ = 0;
    enum class Placement { floating, stowed, expanded };
    Placement placement_ = Placement::floating;
    bool IsStowed() const { return placement_ != Placement::floating; }
    bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
    void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
    ULONGLONG stowedGeometryAuditAt_ = 0;
    bool repositionRecoveryPending_ = false;
    ULONGLONG repositionRetryAt_ = 0;
    ULONGLONG dpiRetryAt_ = 0;
    void BeginGeometrySettling(ULONGLONG until) noexcept {
/* PRODUCTION_SETTLE */
    }
};

constexpr unsigned kDisplayChange = 0x007E;
constexpr unsigned kSettingChange = 0x001A;
constexpr unsigned kDpiChanged = 0x02E0;
constexpr unsigned long long kWindowMs = 20000;

static MonitorBox box(long long l, long long t, long long r, long long b,
                      long long wl, long long wt, long long wr, long long wb,
                      bool primary, unsigned dpi = 96) {
    MonitorBox m;
    m.left = l; m.top = t; m.right = r; m.bottom = b;
    m.workLeft = wl; m.workTop = wt; m.workRight = wr; m.workBottom = wb;
    m.primary = primary;
    m.dpi = dpi;
    return m;
}

int main() {
    // Order-independent, untruncated comparison.
    DisplayTopology two_a{box(0,0,1920,1080, 0,0,1920,1040, true),
                          box(1920,0,3840,1080, 1920,0,3840,1040, false)};
    DisplayTopology two_b{box(1920,0,3840,1080, 1920,0,3840,1040, false),
                          box(0,0,1920,1080, 0,0,1920,1040, true)};
    assert(two_a.size() == 2);
    assert(SameDisplayTopology(two_a, two_b));           // order independent
    assert(!SameDisplayTopology(two_a, DisplayTopology{two_a[0]}));  // count differs
    DisplayTopology many;
    for (int index = 0; index < 40; ++index) {
        auto monitor = two_a[0];
        monitor.left = index * 1920;
        many.push_back(monitor);
    }
    DisplayTopology reversed(many.rbegin(), many.rend());
    assert(SameDisplayTopology(many, reversed));
    reversed[0].dpi = 144;
    assert(!SameDisplayTopology(many, reversed));

    // A real work-area change (taskbar auto-hide => work area grows to full).
    DisplayTopology work = two_a; work[0].workBottom = 1080;
    assert(!SameDisplayTopology(two_a, work));
    // A primary-flag change.
    DisplayTopology prim = two_a; prim[0].primary = false; prim[1].primary = true;
    assert(!SameDisplayTopology(two_a, prim));
    // A DPI-only change (identical rect and work area) is still a real change:
    // the hidden host does not receive every monitor's WM_DPICHANGED, so the
    // probe must carry the effective DPI itself.
    DisplayTopology scaled = two_a;
    scaled[0].dpi = 144;
    assert(!SameDisplayTopology(two_a, scaled));

    // Decision: authoritative messages are boundaries, WM_SETTINGCHANGE alone
    // is not (NULL/unknown lParam is therefore covered: it changes nothing).
    assert(IsDisplayBoundary(kDisplayChange, false, kDisplayChange, kDpiChanged));
    assert(IsDisplayBoundary(kDpiChanged, false, kDisplayChange, kDpiChanged));
    assert(!IsDisplayBoundary(kSettingChange, false, kDisplayChange, kDpiChanged));
    assert(IsDisplayBoundary(kSettingChange, true, kDisplayChange, kDpiChanged));

    // The production deadline update is sensitive: calling it on an unrelated
    // broadcast WOULD extend the window (exactly the old unconditional bug).
    WindowController wc;
    g_now = 1000;
    wc.BeginGeometrySettling(g_now + kWindowMs);
    assert(wc.geometrySettlingUntil_ == 21000);

    // 100 unrelated broadcasts (no topology change) must not move the deadline.
    for (int i = 0; i < 100; ++i) {
        g_now = 5000 + i;
        if (IsDisplayBoundary(kSettingChange, false, kDisplayChange, kDpiChanged)) {
            wc.BeginGeometrySettling(g_now + kWindowMs);
        }
    }
    assert(wc.geometrySettlingUntil_ == 21000);

    // A genuine change does extend; an older deadline never moves it back.
    g_now = 60000;
    if (IsDisplayBoundary(kSettingChange, true, kDisplayChange, kDpiChanged)) {
        wc.BeginGeometrySettling(g_now + kWindowMs);
    }
    assert(wc.geometrySettlingUntil_ == 80000);
    wc.BeginGeometrySettling(50000);
    assert(wc.geometrySettlingUntil_ == 80000);

    // Probe state transition: failure keeps the retained snapshot and reports
    // readFailed; the first success after an invalid baseline is conservative.
    DisplayTopology retained = two_a;
    bool valid = true;
    assert(ApplyTopologyProbe(retained, valid, std::nullopt) == TopologyProbeOutcome::readFailed);
    assert(retained.size() == 2 && valid);               // untouched
    assert(ApplyTopologyProbe(retained, valid, DisplayTopology{}) == TopologyProbeOutcome::readFailed);
    assert(retained.size() == 2 && valid);
    assert(ApplyTopologyProbe(retained, valid, two_a) == TopologyProbeOutcome::unchanged);
    assert(ApplyTopologyProbe(retained, valid, work) == TopologyProbeOutcome::changed);
    bool invalid = false;
    DisplayTopology empty;
    assert(ApplyTopologyProbe(empty, invalid, two_a) == TopologyProbeOutcome::changed);
    assert(invalid && empty.size() == 2);

    // A DPI-only change flows through the probe as a real change.
    DisplayTopology retained_dpi = two_a;
    bool valid_dpi = true;
    assert(ApplyTopologyProbe(retained_dpi, valid_dpi, scaled) == TopologyProbeOutcome::changed);
    assert(retained_dpi[0].dpi == 144);

    // A partial or empty capture is rejected explicitly, never written as a
    // baseline: EnumDisplayMonitors' own return value is not trusted.
    assert(!AcceptTopologyCapture(TopologyCapture{two_a, true}).has_value());
    assert(!AcceptTopologyCapture(TopologyCapture{{}, false}).has_value());
    assert(AcceptTopologyCapture(TopologyCapture{two_a, false}).has_value());
    // A rejected capture leaves the retained snapshot intact for the next probe.
    DisplayTopology retained_fail = two_a;
    bool valid_fail = true;
    assert(ApplyTopologyProbe(retained_fail, valid_fail,
                              AcceptTopologyCapture(TopologyCapture{two_a, true})) ==
           TopologyProbeOutcome::readFailed);
    assert(retained_fail.size() == 2 && valid_fail);

    // Stowed deferral path: BeginGeometrySettling must also keep the audit alive
    // and push the reposition/DPI retries out to the settle deadline, not just
    // move the deadline. This is what keeps a scale-only change from re-homing
    // straight into Explorer's transition.
    WindowController stowed;
    stowed.placement_ = WindowController::Placement::stowed;
    stowed.repositionRecoveryPending_ = true;
    stowed.repositionRetryAt_ = 0;
    stowed.dpiRetryAt_ = 1;
    stowed.stowedGeometryAuditAt_ = 0;
    g_now = 200000;
    stowed.BeginGeometrySettling(g_now + kWindowMs);
    assert(stowed.geometrySettlingUntil_ == 220000);
    assert(stowed.stowedGeometryAuditAt_ == g_now);
    assert(stowed.repositionRetryAt_ == 220000);
    assert(stowed.dpiRetryAt_ == 220000);
    // An unrelated broadcast never reaches BeginGeometrySettling, so it can
    // defer neither the deadline nor the retries.
    for (int index = 0; index < 100; ++index) {
        g_now = 300000 + index;
        if (IsDisplayBoundary(kSettingChange, false, kDisplayChange, kDpiChanged)) {
            stowed.BeginGeometrySettling(g_now + kWindowMs);
        }
    }
    assert(stowed.geometrySettlingUntil_ == 220000);
    assert(stowed.repositionRetryAt_ == 220000);
    assert(stowed.dpiRetryAt_ == 220000);
}
'''
        code = code.replace('/* PRODUCTION_SETTLE */', settle_body)
        with tempfile.TemporaryDirectory(prefix='ledge-display-boundary-') as directory:
            source = Path(directory) / 'tests.cpp'
            source.write_text(code)
            exe = Path(directory) / 'tests'
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(NATIVE), str(source), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)


class CaptureTopologyTests(unittest.TestCase):
    def test_capture_topology_rejects_enum_failure(self):
        # Stub-drives the real App::CaptureDisplayTopology (and the real
        # CollectMonitorBoxes callback) so an EnumDisplayMonitors failure with a
        # non-empty partial list cannot be accepted as a baseline.
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        app = (NATIVE / 'App.cpp').read_text()
        collect_body = function_body(app, 'BOOL CALLBACK CollectMonitorBoxes(')
        capture_body = function_body(
            app, 'std::optional<DisplayTopology> App::CaptureDisplayTopology()')
        probe_body = function_body(app, 'std::optional<bool> App::ProbeDisplayTopologyChanged()')
        message_start = app.index('        case WM_DISPLAYCHANGE:')
        message_end = app.index('        case WM_QUERYENDSESSION:', message_start)
        message_cases = app[message_start:message_end]
        code = r'''
#include <cassert>
#include <cstddef>
#include <optional>
#include <utility>
#include <vector>
#include "DisplayBoundary.h"

using namespace ledge::native;
using HMONITOR = void*;
using HDC = void*;
using LPRECT = void*;
using LPARAM = long long;
using UINT = unsigned;
using BOOL = int;
using HRESULT = long;
struct RECT { long left, top, right, bottom; };
struct MONITORINFO { unsigned cbSize; RECT rcMonitor; RECT rcWork; unsigned dwFlags; };
constexpr unsigned MONITORINFOF_PRIMARY = 1;
constexpr int MDT_EFFECTIVE_DPI = 0;
#define TRUE 1
#define FALSE 0
#define FAILED(hr) ((hr) < 0)

int g_enumResult = 1;
int g_monitorCount = 0;
int g_infoFailAt = -1;
int g_dpiFailAt = -1;
unsigned g_dpi = 96;

BOOL GetMonitorInfoW(HMONITOR monitor, MONITORINFO* info) {
    if (reinterpret_cast<long long>(monitor) == g_infoFailAt) return 0;
    info->rcMonitor = {0, 0, 1920, 1080};
    info->rcWork = {0, 0, 1920, 1040};
    info->dwFlags = MONITORINFOF_PRIMARY;
    return 1;
}
HRESULT GetDpiForMonitor(HMONITOR monitor, int, UINT* x, UINT* y) {
    if (reinterpret_cast<long long>(monitor) == g_dpiFailAt) return -1;
    *x = g_dpi; *y = g_dpi; return 0;
}

// Real production callback, extracted from App.cpp.
BOOL CollectMonitorBoxes(HMONITOR monitor, HDC, LPRECT, LPARAM context) {
/* PRODUCTION_COLLECT */
}

using MONITORENUMPROC = BOOL (*)(HMONITOR, HDC, LPRECT, LPARAM);
BOOL EnumDisplayMonitors(void*, void*, MONITORENUMPROC proc, LPARAM context) {
    for (int index = 0; index < g_monitorCount; ++index) {
        if (!proc(reinterpret_cast<HMONITOR>(static_cast<long long>(index + 1)),
                  nullptr, nullptr, context)) {
            break;
        }
    }
    return g_enumResult;
}

// Real production method, extracted from App.cpp.
constexpr unsigned WM_DISPLAYCHANGE = 0x007E;
constexpr unsigned WM_SETTINGCHANGE = 0x001A;
constexpr unsigned WM_DPICHANGED = 0x02E0;
struct App {
    DisplayTopology displayTopology_;
    bool displayTopologyValid_ = false;
    int invalidations = 0;
    int recoveries = 0;
    int reconciles = 0;
    struct TaskbarCache {
        int invalidations = 0;
        void Invalidate() { ++invalidations; }
    } taskbarCache_;
    void InvalidateTaskbarTargets() { ++invalidations; }
    void RecoverPendingMoves(void*, const wchar_t*) { ++recoveries; }
    void ScheduleGeometryReconcile() { ++reconciles; }
    std::optional<DisplayTopology> CaptureDisplayTopology() const {
/* PRODUCTION_CAPTURE */
    }
    std::optional<bool> ProbeDisplayTopologyChanged() {
/* PRODUCTION_PROBE */
    }
    long HandleDisplayMessage(unsigned message) {
        switch (message) {
/* PRODUCTION_MESSAGE_CASES */
        default: return -1;
        }
    }
};

int main() {
    App app;
    DisplayTopology baseline{{0, 0, 1920, 1080, 0, 0, 1920, 1040, true, 96}};
    bool valid = true;

    g_enumResult = 1; g_monitorCount = 2;
    auto good = app.CaptureDisplayTopology();
    assert(good.has_value() && good->size() == 2);

    // EnumDisplayMonitors FALSE with a non-empty partial list must be rejected
    // and must not overwrite the retained baseline.
    g_enumResult = 0; g_monitorCount = 2;
    assert(!app.CaptureDisplayTopology().has_value());
    assert(ApplyTopologyProbe(baseline, valid, app.CaptureDisplayTopology()) ==
           TopologyProbeOutcome::readFailed);
    assert(baseline.size() == 1 && valid);

    // A per-monitor read failure mid-enumeration is rejected too.
    g_enumResult = 1; g_infoFailAt = 2;
    assert(!app.CaptureDisplayTopology().has_value());
    g_infoFailAt = -1;
    g_dpiFailAt = 2;
    assert(!app.CaptureDisplayTopology().has_value());
    g_dpiFailAt = -1;
    g_dpi = 0;
    assert(!app.CaptureDisplayTopology().has_value());
    g_dpi = 96;

    // Enum TRUE but zero monitors is rejected.
    g_monitorCount = 0;
    assert(!app.CaptureDisplayTopology().has_value());

    // Drive the production message branch: an invalid startup baseline stays
    // invalid through failures, then conservatively reconciles on first success.
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(!app.displayTopologyValid_ && app.recoveries == 0);
    g_monitorCount = 1;
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.displayTopologyValid_ && app.recoveries == 1);
    for (int index = 0; index < 100; ++index) {
        app.HandleDisplayMessage(WM_SETTINGCHANGE);
    }
    assert(app.recoveries == 1 && app.reconciles == 1);
    assert(app.invalidations == 1 && app.taskbarCache_.invalidations == 1);

    // A DPI-only change first observed in a failed, non-empty enumeration must
    // not consume the change. The next complete read must still reconcile it.
    g_dpi = 144;
    g_enumResult = 0;
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.recoveries == 1 && app.displayTopology_[0].dpi == 96);
    g_enumResult = 1;
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.recoveries == 2 && app.displayTopology_[0].dpi == 144);
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.recoveries == 2);

    // An incomplete callback or empty read cannot replace a valid snapshot.
    g_monitorCount = 2;
    g_infoFailAt = 2;
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.recoveries == 2 && app.displayTopology_.size() == 1);
    g_infoFailAt = -1;
    g_monitorCount = 0;
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.recoveries == 2 && app.displayTopology_.size() == 1);
    g_monitorCount = 2;
    app.HandleDisplayMessage(WM_SETTINGCHANGE);
    assert(app.recoveries == 3 && app.displayTopology_.size() == 2);

    // Authoritative messages always recover even when the capture fails.
    g_enumResult = 0;
    app.HandleDisplayMessage(WM_DISPLAYCHANGE);
    app.HandleDisplayMessage(WM_DPICHANGED);
    assert(app.recoveries == 5 && app.reconciles == 5);
    assert(app.invalidations == 5 && app.taskbarCache_.invalidations == 5);
    assert(app.displayTopology_.size() == 2 && app.displayTopology_[0].dpi == 144);
}
'''
        code = code.replace('/* PRODUCTION_COLLECT */', collect_body)
        code = code.replace('/* PRODUCTION_CAPTURE */', capture_body)
        code = code.replace('/* PRODUCTION_PROBE */', probe_body)
        code = code.replace('/* PRODUCTION_MESSAGE_CASES */', message_cases)
        with tempfile.TemporaryDirectory(prefix='ledge-capture-topology-') as directory:
            source = Path(directory) / 'tests.cpp'
            source.write_text(code)
            exe = Path(directory) / 'tests'
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(NATIVE), str(source), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)


if __name__ == '__main__':
    unittest.main()

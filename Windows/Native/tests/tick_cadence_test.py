"""Exercise production timer/identity-refresh gates without a Win32 desktop.

Win32 calls are recording fakes. This validates scheduling and failure recovery,
not actual timer delivery, CPU usage, Explorer restart or animation appearance.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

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


class TickCadenceTests(unittest.TestCase):
    def test_destroyed_pin_releases_fast_tick_demand(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        pin = (NATIVE / 'PinControl.cpp').read_text()
        header = (NATIVE / 'PinControl.h').read_text()
        # The pin window's own handler, not the outline window's.
        start = pin.index('        case WM_NCDESTROY:', pin.index('LRESULT PinControl::HandleMessage'))
        end = pin.index('        default:', start)
        destroyed = pin[start:end].split('case WM_NCDESTROY:', 1)[1]
        # Compile the actual destruction paths, Tick and cadence demand. Native
        # window operations are inert: explicit Destroy cannot accidentally pass
        # by receiving a fake WM_NCDESTROY as well.
        code = r'''
#include <algorithm>
#include <cassert>
#include <functional>
#include "TickPolicy.h"
using HWND = void*;
using UINT = unsigned;
using LRESULT = long long;
using WPARAM = unsigned long long;
using LPARAM = long long;
constexpr unsigned GWLP_USERDATA = 0;
constexpr double kEnterDurationSeconds = .16, kExitDurationSeconds = .10, kTabMotionSeconds = .18;
namespace ledge::core {
enum class AnimationStyle { easeOut, easeIn };
double animationProgress(AnimationStyle, double n) { return n; }
}
bool IsWindow(HWND window) { return window != nullptr; }
void DestroyWindow(HWND) {}
void SetWindowLongPtrW(HWND, unsigned, long long) {}
LRESULT DefWindowProcW(HWND, UINT, WPARAM, LPARAM) { return 0; }
template<class... T> void Log(const wchar_t*, T...) {}
struct PinControl {
    HWND window_ = reinterpret_cast<HWND>(1);
    HWND tooltip_ = nullptr, owner_ = nullptr, instance_ = nullptr;
    unsigned threadId_ = 1, ownerThreadId_ = 1, ownerProcessId_ = 1;
    bool initialized_ = true, windowDestroying_ = false, presented_ = true;
    bool hasLayout_ = true, hasAppliedFrame_ = true, hasAppliedAlpha_ = true;
    double visualProgress_ = .5, visualStart_ = 0, visualTarget_ = 1, visualStartedAt_ = 0;
    bool visualClockStarted_ = true;
    // Both clocks run, so each destruction path must stop the tab clock too.
    double tabProgress_ = .5, tabStart_ = 0, tabTarget_ = 1, tabStartedAt_ = 0;
    bool tabClockStarted_ = true, clickThrough_ = true;
    HWND outline_ = nullptr;
    bool outlineWanted_ = false;
    std::function<void()> onToggle_;
    bool HasLiveWindow() const { return window_ != nullptr && !windowDestroying_; }
    void ClearPointerState(HWND, bool) {}
    void ApplyFrameAndAlpha() {}
    void HideIfVisible(HWND) {}
    static double NowSeconds() { return 1; }
    void Tick();
    void Destroy();
    // PRODUCTION_DEMAND
    LRESULT HandleNcDestroy(HWND window, UINT message = 0, WPARAM wParam = 0, LPARAM lParam = 0) {
        // PRODUCTION_NCDESTROY
    }
};
'''
        code = code.replace('// PRODUCTION_DEMAND', function(header, 'bool NeedsFastTick()'))
        code = code.replace('// PRODUCTION_NCDESTROY', destroyed)
        code += '\n' + function(pin, 'void PinControl::Tick()')
        code += '\n' + function(pin, 'void PinControl::Destroy()')
        code += r'''
int main() {
    PinControl pin;
    assert(pin.NeedsFastTick());
    pin.HandleNcDestroy(reinterpret_cast<HWND>(2));
    assert(pin.NeedsFastTick()); // another HWND cannot invalidate this animation
    pin.HandleNcDestroy(pin.window_);
    for (int i = 0; i < 100; ++i) pin.Tick();
    assert(!pin.NeedsFastTick());
    assert(ledge::native::WindowTickInterval(pin.NeedsFastTick(), true) == 32u);
    PinControl released;
    assert(released.NeedsFastTick());
    released.Destroy();
    for (int i = 0; i < 100; ++i) released.Tick();
    assert(!released.NeedsFastTick());
    assert(ledge::native::WindowTickInterval(released.NeedsFastTick(), true) == 32u);
}
'''
        with tempfile.TemporaryDirectory(prefix='ledge-pin-cadence-') as directory:
            source = Path(directory) / 'tests.cpp'
            source.write_text(code)
            exe = Path(directory) / 'tests'
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(NATIVE), str(source), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)

    def test_production_gates(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        app = (NATIVE / 'App.cpp').read_text()
        cadence = function(app, 'bool App::UpdateTimerCadence() noexcept')
        # Preserve the entire production identity gate; replace only the work
        # after that gate with a counter so no Explorer process is accessed.
        bridge = function((NATIVE / 'TaskbarHookBridge.cpp').read_text(),
                          'void TaskbarHookBridge::Refresh(bool force) noexcept')
        gate = bridge[:bridge.index('    DWORD processId = 0;')]
        code = r'''
#include <cassert>
#include "TickPolicy.h"
using ULONGLONG = unsigned long long;
using namespace ledge::native;
constexpr unsigned kWindowTimerId = 1, TIMERR_NOERROR = 0;
constexpr ULONGLONG kBootstrapRetryMs = 500;
unsigned timerCalls = 0, beginCalls = 0, endCalls = 0, recordedInterval = 0;
bool timerOK = true, precisionOK = true;
ULONGLONG now = 1;
int SetTimer(int, unsigned, unsigned interval, void*) {
    ++timerCalls; recordedInterval = interval; return timerOK;
}
unsigned GetLastError() { return 5; }
unsigned timeBeginPeriod(unsigned) { ++beginCalls; return precisionOK ? 0 : 1; }
void timeEndPeriod(unsigned) { ++endCalls; }
ULONGLONG GetTickCount64() { return now; }
template<class... T> void Log(const wchar_t*, T...) {}
struct App {
    int messageWindow_ = 1;
    bool timerRegistered_ = false, timerResolutionRaised_ = false;
    unsigned windowTimerIntervalMs_ = 0;
    struct Windows {
        unsigned interval = 250;
        unsigned TickIntervalMs() const { return interval; }
    } windows_;
    bool UpdateTimerCadence() noexcept;
};
struct TaskbarHookBridge {
    int hookModule_ = 1, messageWindow_ = 1;
    ULONGLONG lastIdentityRefreshTick_ = 0;
    unsigned resolutions = 0;
    void Refresh(bool force = false) noexcept;
};
'''
        code += cadence + '\n' + gate + '    ++resolutions;\n}\n'
        code += r'''
int main() {
    assert(WindowTickInterval(false, false) == 250);
    assert(WindowTickInterval(false, true) == 32);
    assert(WindowTickInterval(true, false) == 8);
    assert(WindowTickInterval(true, true) == 8);
    App app;
    assert(app.UpdateTimerCadence());
    assert(timerCalls == 1 && recordedInterval == 250 && beginCalls == 0);
    assert(app.UpdateTimerCadence() && timerCalls == 1); // no periodic reset/starvation
    app.windows_.interval = 8;
    assert(app.UpdateTimerCadence());
    assert(timerCalls == 2 && beginCalls == 1 && app.timerResolutionRaised_);
    assert(app.UpdateTimerCadence() && beginCalls == 1);
    app.windows_.interval = 32;
    timerOK = false;
    assert(!app.UpdateTimerCadence());
    assert(app.windowTimerIntervalMs_ == 8 && app.timerResolutionRaised_ && endCalls == 0);
    timerOK = true;
    assert(app.UpdateTimerCadence());
    assert(app.windowTimerIntervalMs_ == 32 && !app.timerResolutionRaised_ && endCalls == 1);
    precisionOK = false;
    app.windows_.interval = 8;
    assert(app.UpdateTimerCadence() && !app.timerResolutionRaised_);
    app.windows_.interval = 250;
    assert(app.UpdateTimerCadence() && endCalls == 1); // no unbalanced release
    app.messageWindow_ = 0;
    assert(!app.UpdateTimerCadence());
    TaskbarHookBridge bridge;
    bridge.Refresh(); assert(bridge.resolutions == 1);
    for (now = 2; now <= 500; ++now) bridge.Refresh();
    assert(bridge.resolutions == 1);
    now = 501; bridge.Refresh(); assert(bridge.resolutions == 2);
    now = 502; bridge.Refresh(true); assert(bridge.resolutions == 3);
    bridge.hookModule_ = 0; bridge.Refresh(true); assert(bridge.resolutions == 3);
}
'''
        with tempfile.TemporaryDirectory(prefix='ledge-tick-') as directory:
            source = Path(directory) / 'tests.cpp'
            source.write_text(code)
            exe = Path(directory) / 'tests'
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(NATIVE), str(source), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)

    def test_first_frame_and_surface_clocks_are_connected(self):
        app = (NATIVE / 'App.cpp').read_text()
        proc = function(app, 'LRESULT CALLBACK App::MessageWindowProc(')
        self.assertLess(proc.index('self->HandleMessage'), proc.index('self->UpdateTimerCadence'))
        self.assertIn('RefreshTaskbarHook(true);', app)
        coordinator = (NATIVE / 'WindowCoordinator.cpp').read_text()
        for callback in ('Click(controller)', 'Hover(controller, entering)',
                         'ContextMenu(controller, point)', 'PointerExited(controller)'):
            self.assertIn(f'HandleIndicator{callback}; PostMessageW(messageWindow_, WM_NULL', coordinator)
        controller = (NATIVE / 'WindowController.h').read_text()
        self.assertIn('animation_.has_value() || indicator_.NeedsFastTick() || pinControl_.NeedsFastTick()', controller)
        self.assertIn('movePreviewWindow_ != nullptr || snapPreview_.NeedsFastTick()', coordinator)
        for surface in ('EdgeIndicator', 'PinControl'):
            self.assertIn('visualClockStarted_', function((NATIVE / f'{surface}.h').read_text(),
                                                         'bool NeedsFastTick()'))

    def test_taskbar_scan_runs_only_on_demand(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        code = r'''
#include <cassert>
#include "TickPolicy.h"
using namespace ledge::native;
int main() {
    static_assert(!TaskbarScanDemanded(false, true, 0, 0));      // nothing stowed
    static_assert(TaskbarScanDemanded(true, true, 0, 0));        // pointer in band
    static_assert(TaskbarScanDemanded(true, false, 100, 3100));  // lingering
    static_assert(!TaskbarScanDemanded(true, false, 3100, 3100));// linger expired
    static_assert(!TaskbarScanDemanded(true, false, 0, 0));      // idle desktop
}
'''
        with tempfile.TemporaryDirectory(prefix='ledge-scan-') as directory:
            source = Path(directory) / 'scan.cpp'
            source.write_text(code)
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Werror', '-fsyntax-only',
                            '-I', str(NATIVE), str(source)], check=True)
        worker = (NATIVE / 'TaskbarIntent.cpp').read_text()
        loop = worker[worker.index('while (!stopping.load())'):]
        sleep = loop.index('if (!demanded.load())')
        self.assertLess(sleep, loop.index('Scan(automation.Get()'))
        self.assertIn('WaitForSingleObject(wake.value, INFINITE)', loop[sleep:loop.index('Scan(')])
        demand = function(worker, 'void Cache::SetDemand(')
        # A rising edge wakes the worker without discarding cached identity.
        self.assertIn('exchange(demanded) != demanded && demanded', demand)
        self.assertIn('SetEvent(state_->wake.value)', demand)
        self.assertNotIn('Invalidate()', demand)
        app = (NATIVE / 'App.cpp').read_text()
        timer = app[app.index('            if (wParam == kWindowTimerId) {'):]
        self.assertLess(timer.index('RefreshTaskbarTargets();'), timer.index('UpdateTaskbarScanDemand();'))
        update = function(app, 'void App::UpdateTaskbarScanDemand()')
        self.assertIn('windows_.HasStowedWindow()', update)
        self.assertIn('taskbarCache_.SetDemand(TaskbarScanDemanded(', update)
        # The worker wakes on approach, well before the census band.
        self.assertIn('PointerInTaskbarBand(kTaskbarScanApproachMargin)', update)
        self.assertIn('kTaskbarScanApproachMargin = 200;', app)

    def test_snap_preview_drag_samples_skip_no_op_window_writes(self):
        preview = (NATIVE / 'SnapPreview.cpp').read_text()
        show = function(preview, 'bool SnapPreview::Show(')
        self.assertEqual(show.count('InvalidateRect('), 1)
        self.assertIn('if (repaintInPlace && HasLiveWindow()) InvalidateRect', show)
        apply = function(preview, 'bool SnapPreview::ApplyFrame(')
        self.assertIn('if (frameChanged || (show && !visible))', apply)
        self.assertIn('(visible ? SWP_NOZORDER : 0)', apply)
        self.assertIn('if (opacity != appliedOpacity_ || !visible)', apply)
        self.assertIn('if (frameChanged || !visible) InvalidateRect', apply)
        hide = function(preview, 'void SnapPreview::Hide(')
        self.assertIn('IsWindowVisible(window_)) ShowWindow(window_, SW_HIDE)', hide)
        coordinator = (NATIVE / 'WindowCoordinator.cpp').read_text()
        update = coordinator[coordinator.index('const auto customColor = config_.ConfiguredIndicatorColor(movePreviewImagePath_);'):]
        update = update[:update.index('snapPreview_.Show(')]
        self.assertIn('!movePreviewAccent_) {', update)

    def test_destroy_generation_maps_stay_bounded(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        code = r'''
#include <cassert>
#include <unordered_map>
#include "DestroyGenerations.h"
using namespace ledge::native;
int main() {
    std::unordered_map<int, unsigned long long> map;
    unsigned long long next = 0;
    for (int hwnd = 1; hwnd <= 100000; ++hwnd) {
        map[hwnd] = ++next;
        PruneDestroyGenerations(map, next, 7);
        assert(map.size() <= kDestroyGenerationCap + 1);
    }
    assert(map.count(7) == 1);             // the protected window survives
    assert(map.count(100000) == 1);        // recent destroys are kept
    assert(map.count(100000 - 1000) == 1);
    assert(map.count(50) == 0);            // ancient ones are gone
}
'''
        with tempfile.TemporaryDirectory(prefix='ledge-destroy-') as directory:
            source = Path(directory) / 'destroy.cpp'
            source.write_text(code)
            exe = Path(directory) / 'destroy'
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(NATIVE), str(source), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)
        app = (NATIVE / 'App.cpp').read_text()
        noted = function(app, 'ULONGLONG App::NoteWindowDestroyed(')
        self.assertIn('PruneDestroyGenerations(windowDestroyGenerations_', noted)
        coordinator = (NATIVE / 'WindowCoordinator.cpp').read_text()
        destroyed = function(coordinator, 'void WindowCoordinator::HandleDestroyed(')
        self.assertIn('PruneDestroyGenerations(destroyGenerations_', destroyed)
        self.assertIn('movePreviewWindow_);', destroyed)


if __name__ == '__main__':
    unittest.main()

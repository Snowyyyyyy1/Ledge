#!/usr/bin/env python3
"""Headless production sleep/audit/rehome flow, with paused external effects.

Run from macOS/: python3 -B Tests/run-sleep-wake-tests.py
Like the focus runner, extracts exact production members into effect fixtures.
No copied lifecycle decisions, real AX calls, activation, or persistence writes.
"""
from pathlib import Path
import shutil
import tempfile

from headless_runner_support import copy_glob, require_files, run_swift_tests


def section(text, start, end):
    assert text.count(start) == 1, start
    tail = text.split(start, 1)[1]
    assert tail.count(end) == 1, end
    return start + tail.split(end, 1)[0]


def main():
    macos = Path(__file__).resolve().parents[1]
    source = macos / 'Sources/Ledge'
    fixture_dir = macos / 'Tests/SleepWake'
    required = [
        source / name
        for name in (
            'WindowSession.swift', 'WindowSession+Teardown.swift',
            'WindowSession+Chrome.swift', 'WindowSession+Audit.swift',
            'WindowSession+Display.swift', 'SessionCoordinator+Lifecycle.swift',
            'SessionCoordinator.swift', 'AppFocusProbe.swift', 'SnapModel.swift',
            'SettlingWindow.swift', 'ExpandedWatchPolicy.swift',
        )
    ]
    required += [fixture_dir / name for name in ('SleepWakeTests.swift', 'HeadlessSupport.swift')]
    require_files(required, label='sleep/wake fixtures')
    scratch = Path(tempfile.mkdtemp(prefix='ledge-sleep-tests-'))
    tests = scratch / 'Tests'
    tests.mkdir()
    session = (source / 'WindowSession.swift').read_text()
    teardown = (source / 'WindowSession+Teardown.swift').read_text()
    lifecycle = (source / 'SessionCoordinator+Lifecycle.swift').read_text()
    coordinator = (source / 'SessionCoordinator.swift').read_text()
    probe = (source / 'AppFocusProbe.swift').read_text()
    members = section(session, '    var generation = 0 {', '    /// 窗口已挪到屏外')
    members += section(session, '    struct ExpandRecoveryIntent:', '    /// Pin controls')
    members += section(session, '    func cancelPinnedRaise()', '    enum CollapseReason')
    members += section(teardown, '    func cancelAXRediscovery()', '    // MARK: - Device sleep suspension')
    members += section(teardown, '    func suspendForDeviceSleep()', '    func probeWakeReadiness(')
    members += section(teardown, '    func resumeAfterDeviceWake(', '    /// 找不到替代句柄')
    members += section(teardown, '    func retryAXRediscoveryIfNeeded(', '    func handleWindowEvent(')
    # collapseDidNotLand 在上面这段里被测;collapse() 本身不在任何抽取区。
    # 契约:收起没落地必须交给它,否则这里的测试测的是一个没人调用的函数。
    collapse_body = section(session, '    func collapse(reason: CollapseReason = .automatic) async -> CollapseResult {', '    func beginFocusHandoff()')
    assert 'return await collapseDidNotLand(' in collapse_body, 'collapse() must route a non-landed commit through collapseDidNotLand'
    expand_body = section(session, '    func expand(\n', '    func collapse(reason: CollapseReason = .automatic)')
    assert 'await expandDidNotLand {' in expand_body, 'expand() must route a non-landed commit through expandDidNotLand'
    reachable_body = section(teardown, '    private func ensureReachable(', '    func restoreAndRelease()')
    assert 'await recoverFromFailedReachabilityRead(' in reachable_body, 'ensureReachable() must resolve a failed read through recoverFromFailedReachabilityRead'
    # countsTowardQuitPrompt 在抽取区里被测;shutdown() 与 abandonAXRecovery 不在任何抽取区。
    shutdown_body = section(coordinator, '    func shutdown() async -> Int {', 'func prepareUpdateHandoff() -> Bool {')
    assert 'session.countsTowardQuitPrompt(outcome,' in shutdown_body, 'shutdown() must count stranded windows through countsTowardQuitPrompt'
    abandon_body = section(teardown, '    private func abandonAXRecovery(', '    func cancelAXRediscovery()')
    assert 'windowServerShowsReachable(' in abandon_body and 'WindowSurfaces.bounds(of:' not in abandon_body, 'abandonAXRecovery() must judge a hidden window through windowServerShowsReachable'
    members += section(teardown, '    private func isCurrentTeardown(', '    /// commitPosition 本身')
    members += section(teardown, '    private func resumePendingExpandIfNeeded(', '    private static let axRediscoveryAttempts')
    members += section(teardown, '    func releaseAfterWindowGone(', '    /// 只允许当前交还')
    members += section(session, '    func applyPinnedState(', '    func cancelPinnedRaise()')
    chrome = (source / 'WindowSession+Chrome.swift').read_text()
    members += section(chrome, '    func startPinnedRaise()', '    /// 显式收起入口')
    # Remove only imports from whole production extensions (keep bodies intact).
    for name in ('WindowSession+Audit.swift', 'WindowSession+Display.swift'):
        text = (source / name).read_text()
        text = '\n'.join(line for line in text.splitlines() if not line.startswith('import '))
        (tests / name).write_text('import Foundation\nimport CoreGraphics\n' + text)
    lifecycle_members = section(lifecycle, '    @objc func systemWillSleep()', '    // MARK: - 一致性审计')
    audit_state = section(coordinator, '    /// 语义注释随 runAudit', '    // MARK: - 清理')
    # The wake recovery task references the production backoff constants, which sit
    # between the lifecycle event handlers and startAudit. Keep those constants in
    # the extracted fixture so this runner tests the same retry policy as the app.
    lifecycle_members += section(lifecycle, '    private static let auditTick:', '    /// 事件驱动覆盖')
    lifecycle_members += section(lifecycle, '    func runAudit(', '    // MARK: - App 退出')
    lifecycle_members += section(coordinator, '    func removeSession(', '    // MARK: - 快捷键')
    copy_glob(fixture_dir, tests, label='sleep/wake fixtures')
    for file in sorted(fixture_dir.glob('*.swift')):
        text = (tests / file.name).read_text().replace('// PRODUCTION_SESSION_MEMBERS', members)
        text = text.replace('// PRODUCTION_AUDIT_STATE', audit_state)
        text = text.replace('// PRODUCTION_RESCUE_TOUCH_FIELDS', section(session, '    var lastRescueTouch:', '    // SPEC §5'))
        text = text.replace('// PRODUCTION_COORDINATOR_MEMBERS', lifecycle_members)
        (tests / file.name).write_text(text)
    gate = section(probe, 'final class FocusWriteGate:', '// 读一个 App')
    (tests / 'FocusWriteGate.swift').write_text('import Foundation\n'+gate)
    for name in ('SnapModel', 'SettlingWindow', 'ExpandedWatchPolicy'):
        shutil.copy2(source / f'{name}.swift', tests)
    (scratch / 'Package.swift').write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "SleepWakeTests", platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "SleepWakeTests", path: "Tests")])
''')
    return run_swift_tests(scratch, label='sleep/wake tests')


if __name__ == '__main__':
    raise SystemExit(main())

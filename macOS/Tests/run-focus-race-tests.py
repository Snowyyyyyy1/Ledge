#!/usr/bin/env python3
"""Exercise production focus control flow with headless, paused OS/AX effects.

Run from macOS/: python3 -B Tests/run-focus-race-tests.py
Like the EUI runner, uses a temporary dependency-free Swift package and leaves
its test.log for inspection. Extracts the actual owned methods/blocks (not copies
of their logic), since the app's WindowSession cannot run without an app host.
No project.yml changes, real application activation, or AX IPC are involved.
"""
from pathlib import Path
import shutil
import tempfile

from headless_runner_support import copy_glob, require_files, run_swift_tests


def section(text, start, end):
    assert text.count(start) == 1, f"Expected unique start: {start!r}"
    tail = text.split(start, 1)[1]
    assert tail.count(end) == 1, f"Expected unique end: {end!r}"
    return start + tail.split(end, 1)[0]


def main():
    macos = Path(__file__).resolve().parents[1]
    source = macos / "Sources/Ledge"
    session = (source / "WindowSession.swift").read_text()
    reveal = (source / "SessionCoordinator+Reveal.swift").read_text()
    probe = (source / "AppFocusProbe.swift").read_text()
    fixture_dir = macos / "Tests/FocusRaces"
    required = [
        source / f"{name}.swift"
        for name in ("FrontYieldPolicy", "FocusIntentPolicy", "FocusOwnership")
    ]
    required += [
        macos / f"Tests/LedgeTests/{name}Tests.swift"
        for name in ("FrontYieldPolicy", "FocusIntentPolicy", "FocusOwnership")
    ]
    required += [fixture_dir / name for name in ("FocusRaceTests.swift", "HeadlessSupport.swift")]
    require_files(required, label="focus race fixtures")
    scratch = Path(tempfile.mkdtemp(prefix="ledge-focus-tests-"))
    tests = scratch / "Tests"
    tests.mkdir()
    for name in ("FrontYieldPolicy", "FocusIntentPolicy", "FocusOwnership"):
        shutil.copy2(source / f"{name}.swift", tests)
        shutil.copy2(macos / f"Tests/LedgeTests/{name}Tests.swift", tests)
    copy_glob(fixture_dir, tests, label="focus race fixtures")

    generated = "import ApplicationServices\nimport Foundation\n"
    generated += section(probe, "final class FocusWriteGate:", "// 读一个 App")
    generated += "\n@MainActor extension SessionCoordinator {\n"
    generated += section(reveal, "    func handOffKeyboard(\n", "    /// 一次 AX 扫描")
    generated += section(reveal, "    private func handleActivation(", "    /// 唤回哪一个:")
    generated += "    func runActivationForTest() async { await handleActivation(pid: 200, bundleID: \"test.app\") }\n"
    generated += "}\n@MainActor extension AppFocusProbe {\n"
    generated += section(probe, "    static func focus(\n", "    private static func verifyFocusedWindow(")
    generated += "}\n@MainActor final class WindowSession {\n"
    generated += """
    let pid: pid_t = 200
    let windowID: CGWindowID = 42
    let windowBox = AXElementBox(element: 42)
    let tag = "test.window"
    enum Placement { case snapped, expanded; var edge: Int? { 1 } }
    var isExpanded: Bool { if case .expanded = placement { return true }; return false }
    var placement = Placement.snapped
    let geometry = FakeGeometry()
    private var focusHandoffGate: FocusWriteGate?
    struct ExpandIntent { var activate = true }
    struct ActiveExpand { let token: UInt64; var intent = ExpandIntent() }
    var activeExpand: ActiveExpand? = ActiveExpand(token: 1)
    var activeExpandIntent: ExpandIntent { activeExpand?.intent ?? ExpandIntent() }
    static func logTag(bundleID: String, windowID: CGWindowID?) -> String { bundleID }
"""
    generated += section(session, "    var generation = 0 {", "    /// 窗口已挪到屏外")
    generated += section(session, "    func beginFocusHandoff()", "    // MARK: - 展开态离开检测")
    generated += "    func finishExpandFocus() async {\n"
    generated += "        let gen = generation\n        let expandToken = activeExpand?.token\n"
    generated += section(
        session,
        "        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier\n",
        "        // focus 是展开末尾最后一个异步边界",
    )
    generated += "    }\n}\n"
    (tests / "ProductionFocus.swift").write_text(generated)
    (scratch / "Package.swift").write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FocusRaceTests",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "FocusRaceTests", path: "Tests")]
)
''')
    return run_swift_tests(scratch, label="focus race tests")


if __name__ == "__main__":
    raise SystemExit(main())

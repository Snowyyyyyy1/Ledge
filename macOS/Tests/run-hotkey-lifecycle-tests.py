#!/usr/bin/env python3
"""Run the production hotkey lifecycle methods against paused fake effects.

The Swift package is generated from the exact methods in
SessionCoordinator+Hotkeys.swift. The fixture supplies only OS/session effects;
it does not reimplement lifecycle policy.
"""
from pathlib import Path
import tempfile
import shutil

from headless_runner_support import copy_glob, require_files, run_swift_tests


def section(text: str, start: str, end: str) -> str:
    assert text.count(start) == 1, f"expected one start marker: {start!r}"
    tail = text.split(start, 1)[1]
    assert tail.count(end) == 1, f"expected one end marker: {end!r}"
    return start + tail.split(end, 1)[0]


def main() -> int:
    macos = Path(__file__).resolve().parents[1]
    source = macos / "Sources/Ledge/SessionCoordinator+Hotkeys.swift"
    tests = macos / "Tests/HotkeyLifecycle"
    require_files(
        [
            source,
            tests / "HotkeyLifecycleTests.swift",
            macos / "Sources/Ledge/GlobalHotkeys.swift",
            tests / "HotkeyRegistrationTests.swift",
        ],
        label="hotkey lifecycle fixtures",
    )
    scratch = Path(tempfile.mkdtemp(prefix="ledge-hotkey-lifecycle-"))
    package_tests = scratch / "Tests"
    package_tests.mkdir()

    production = source.read_text()
    methods = section(
        production,
        "    func stowFrontmostWindow()",
        "    /// 收纳窗口的稳定次序",
    )
    methods += section(
        production,
        "    func handleHotkey()",
        "    // MARK: - 状态栏菜单出口",
    )
    methods += section(
        production,
        "    func toggleFromMenu(sessionID: UUID)",
        "    /// 逃生出口",
    )
    (package_tests / "ProductionHotkeys.swift").write_text(
        "import AppKit\nimport Foundation\n" +
        "@MainActor extension SessionCoordinator {\n" + methods + "}\n"
    )
    copy_glob(tests, package_tests, label="hotkey lifecycle fixtures")
    shutil.copy2(macos / "Sources/Ledge/GlobalHotkeys.swift", package_tests / "GlobalHotkeys.swift")

    (scratch / "Package.swift").write_text("""// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "HotkeyLifecycleTests",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "HotkeyLifecycleTests", path: "Tests")]
)
""")
    return run_swift_tests(scratch, label="hotkey lifecycle tests")


if __name__ == "__main__":
    raise SystemExit(main())

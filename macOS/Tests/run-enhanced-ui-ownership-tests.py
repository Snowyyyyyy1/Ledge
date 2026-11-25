#!/usr/bin/env python3
"""Run the real EUI ownership class without an app host, AX, or build-config edits.

Usage (from macOS/): python3 -B Tests/run-enhanced-ui-ownership-tests.py
Copies sources into a temporary dependency-free Swift package. Stand-ins trap if
production AX transport is reached. Failed packages remain for review evidence;
successful packages are removed to keep the self-hosted runner bounded.
"""
from pathlib import Path
import shutil
import tempfile

from headless_runner_support import copy_glob, require_files, run_swift_tests


def main():
    macos = Path(__file__).resolve().parents[1]
    source = macos / "Sources/Ledge"
    fixture_dir = macos / "Tests/EnhancedUIOwnership"
    require_files(
        [
            source / "EnhancedUIOwnership.swift",
            source / "EnhancedUIReading.swift",
            fixture_dir / "EnhancedUIOwnershipTests.swift",
            fixture_dir / "HeadlessSupport.swift",
        ],
        label="enhanced UI ownership fixtures",
    )
    scratch = Path(tempfile.mkdtemp(prefix="ledge-eui-tests-"))
    tests = scratch / "Tests"
    tests.mkdir()
    for name in ("EnhancedUIOwnership.swift", "EnhancedUIReading.swift"):
        shutil.copy2(source / name, tests / name)
    copy_glob(fixture_dir, tests, label="enhanced UI ownership fixtures")
    (scratch / "Package.swift").write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "EnhancedUIOwnershipTests",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "EnhancedUIOwnershipTests", path: "Tests")]
)
''')
    return run_swift_tests(scratch, label="enhanced UI ownership tests")


if __name__ == "__main__":
    raise SystemExit(main())

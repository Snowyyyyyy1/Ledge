#!/usr/bin/env python3
"""Run real WindowSurfaces parsing and audit decisions without an app host.

Usage (from macOS/): python3 -B Tests/run-window-presence-tests.py
Copies unmodified production sources into a temporary Swift package. Test-only
stand-ins intercept CG reads and spy on audit release requests; AX, geometry
writes and persistence access trap. No project.yml or generated-project edits.
Keeps the package and test.log as validation evidence.
"""
from pathlib import Path
import shutil
import tempfile

from headless_runner_support import copy_glob, require_files, run_swift_tests


def main():
    macos = Path(__file__).resolve().parents[1]
    source = macos / "Sources/Ledge"
    fixture_dir = macos / "Tests/WindowPresence"
    required = [
        source / name
        for name in (
            "WindowSurfaces.swift", "WindowSession+Audit.swift", "RelatedSurfacePolicy.swift",
            "SnapModel.swift", "RescueClaim.swift", "RescueStore.swift",
        )
    ]
    required += [fixture_dir / name for name in ("WindowPresenceTests.swift", "HeadlessSupport.swift")]
    require_files(required, label="window presence fixtures")
    scratch = Path(tempfile.mkdtemp(prefix="ledge-presence-tests-"))
    tests = scratch / "Tests"
    tests.mkdir()
    for name in ("WindowSurfaces.swift", "WindowSession+Audit.swift", "RelatedSurfacePolicy.swift",
                 "SnapModel.swift", "RescueClaim.swift", "RescueStore.swift"):
        shutil.copy2(source / name, tests / name)
    copy_glob(fixture_dir, tests, label="window presence fixtures")
    (scratch / "Package.swift").write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "WindowPresenceTests",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "WindowPresenceTests", path: "Tests")]
)
''')
    return run_swift_tests(scratch, label="window presence tests")


if __name__ == "__main__":
    raise SystemExit(main())

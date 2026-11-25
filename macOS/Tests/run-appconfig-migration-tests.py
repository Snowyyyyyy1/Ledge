#!/usr/bin/env python3
"""Run the production fixed-animation-driver migration against real UserDefaults.

Usage (from macOS/): python3 -B Tests/run-appconfig-migration-tests.py

AppConfig.swift needs an AppKit app host, so the migration decision is extracted
from the production file verbatim and compiled on its own. The fixture supplies no
policy of its own: it only drives the extracted code and reads back a real
UserDefaults. Extending the migration without keeping the marker below breaks the
extraction loudly instead of silently testing a stale copy.
"""
from pathlib import Path
import tempfile

from headless_runner_support import copy_glob, require_files, run_swift_tests


def main() -> int:
    macos = Path(__file__).resolve().parents[1]
    source = macos / "Sources/Ledge/AppConfig.swift"
    fixture_dir = macos / "Tests/AppConfigMigration"
    require_files(
        [source, fixture_dir / "AppConfigMigrationTests.swift"],
        label="app config migration fixtures",
    )

    production = source.read_text()
    marker = "// MARK: - 固定动画驱动迁移"
    assert production.count(marker) == 1, f"expected one migration block marker: {marker!r}"
    migration = production[production.index(marker):]

    scratch = Path(tempfile.mkdtemp(prefix="ledge-appconfig-migration-"))
    tests = scratch / "Tests"
    tests.mkdir()
    (tests / "ProductionMigration.swift").write_text("import Foundation\n\n" + migration)
    copy_glob(fixture_dir, tests, label="app config migration fixtures")

    (scratch / "Package.swift").write_text("""// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "AppConfigMigrationTests",
    platforms: [.macOS(.v15)],
    targets: [.testTarget(name: "AppConfigMigrationTests", path: "Tests")]
)
""")
    return run_swift_tests(scratch, label="app config migration tests")


if __name__ == "__main__":
    raise SystemExit(main())

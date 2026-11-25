#!/usr/bin/env python3
"""Exercise real settle polling and background CG reads with delayed responses."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent

def section(source, start, end):
    assert source.count(start) == 1, start
    return start + source.split(start, 1)[1].split(end, 1)[0]

driver = (ROOT / "Sources/Ledge/WindowGeometryDriver.swift").read_text()
surfaces = (ROOT / "Sources/Ledge/WindowSurfaces.swift").read_text()
harness = (ROOT / "Tests/SettleSampling/SettleHarness.swift").read_text()
harness = harness.replace("    // PRODUCTION_BOUNDS", section(surfaces, "    static func bounds(of", "    /// 这个窗口是否还存在"))
harness = harness.replace("    // PRODUCTION_GATE", section(driver, "    private final class WriteGate:", "    private var activeWriteGate:"))
harness = harness.replace("    // PRODUCTION_SETTLE", section(driver, "    private func awaitTargetAppSettle(", "    /// 目标 App 补间轨迹的诊断输出"))
with tempfile.TemporaryDirectory(prefix="ledge-settle-sampling-") as temp:
    source = Path(temp) / "main.swift"
    source.write_text(harness)
    binary = Path(temp) / "settle-sampling"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", str(source),
                    str(ROOT / "Sources/Ledge/WindowSettlePolicy.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)

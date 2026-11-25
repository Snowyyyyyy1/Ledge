#!/usr/bin/env python3
"""Compile the production audit orchestration against controlled PID delays."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
lifecycle = (ROOT / "Sources/Ledge/SessionCoordinator+Lifecycle.swift").read_text()
audit = lifecycle[lifecycle.index("    func runAudit("):lifecycle.index("    // MARK: - App 退出")]
harness = (ROOT / "Tests/RecoveryPerformance/RecoveryHarness.swift").read_text()
with tempfile.TemporaryDirectory(prefix="ledge-recovery-performance-") as temp:
    source = Path(temp) / "main.swift"
    source.write_text(harness.replace("    // PRODUCTION_AUDIT", audit))
    binary = Path(temp) / "recovery-performance"
    command = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", str(source)]
    subprocess.run(command + ["-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)

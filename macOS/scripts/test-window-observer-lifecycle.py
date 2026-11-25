#!/usr/bin/env python3
"""Run real observer setup/teardown against a deterministic headless AX backend.

Source slices are compiled unchanged; the harness supplies the app/session shell
and AX functions so races require neither a launched app nor Accessibility TCC.
The full application build remains responsible for native AX API type checking.
"""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
executor = (ROOT / "Sources/Ledge/AXExecutor.swift").read_text()
identity = (ROOT / "Sources/Ledge/WindowSession+Identity.swift").read_text()
resources = executor[executor.index("struct AXElementBox:"):executor.index("/// 一次 `perform`")]
observer_extension = "@MainActor\nextension WindowSession {\n" + identity[identity.index("    func setupWindowObserver()"):]
with tempfile.TemporaryDirectory(prefix="ledge-observer-lifecycle-") as temp:
    source = Path(temp) / "ProductionObserver.swift"
    source.write_text("import Foundation\nimport CoreFoundation\n" + resources + observer_extension)
    binary = Path(temp) / "observer-lifecycle"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                    str(source), str(ROOT / "Tests/ObserverLifecycleHarness.swift"),
                    "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)

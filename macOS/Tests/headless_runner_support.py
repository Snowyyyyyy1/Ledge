"""Shared safeguards for source-extracted macOS headless runners."""
from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path
from typing import Iterable


_EXECUTED_RE = re.compile(r"Executed\s+(\d+)\s+tests,\s+with\s+0\s+failures")


def require_files(paths: Iterable[Path], *, label: str) -> None:
    missing = [str(path) for path in paths if not path.is_file()]
    if missing:
        raise RuntimeError(f"Missing {label}: {', '.join(missing)}")


def copy_glob(source_dir: Path, destination_dir: Path, *, label: str) -> list[Path]:
    paths = sorted(source_dir.glob("*.swift"))
    if not paths:
        raise RuntimeError(f"Missing {label}: no Swift fixtures under {source_dir}")
    for path in paths:
        shutil.copy2(path, destination_dir / path.name)
    return paths


def run_swift_tests(scratch: Path, *, label: str, timeout: int = 120) -> int:
    log = scratch / "test.log"
    try:
        with log.open("w") as output:
            result = subprocess.run(
                ["xcrun", "swift", "test", "--package-path", str(scratch)],
                stdout=output,
                stderr=subprocess.STDOUT,
                timeout=timeout,
            )
    except subprocess.TimeoutExpired:
        print(f"FAIL: {label} exceeded {timeout} seconds", flush=True)
        if log.exists():
            print(log.read_text(), flush=True)
        return 1

    output = log.read_text()
    print(output, end="", flush=True)
    if result.returncode != 0:
        return result.returncode

    executed = [int(match) for match in _EXECUTED_RE.findall(output)]
    if not executed or max(executed) <= 0:
        print(f"FAIL: {label} reported no executed XCTest cases", flush=True)
        return 1

    # Self-hosted runners are long-lived. Keep failed packages for inspection,
    # but do not accumulate successful SwiftPM builds and logs indefinitely.
    shutil.rmtree(scratch, ignore_errors=True)
    return 0

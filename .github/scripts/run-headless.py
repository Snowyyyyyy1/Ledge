#!/usr/bin/env python3
"""Run the headless production-flow runners side by side; any failure fails the job.

They share one self-hosted runner, so as matrix jobs they only queued behind each
other. Each script must appear once: the AppConfig suite uses a fixed UserDefaults
name. Four workers match eight in wall time, because sleep wake alone sets it.
"""
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

SCRIPTS = (
    "Tests/run-enhanced-ui-ownership-tests.py",
    "Tests/run-focus-race-tests.py",
    "Tests/run-hotkey-lifecycle-tests.py",
    "scripts/test-window-observer-lifecycle.py",
    "scripts/test-recovery-performance.py",
    "scripts/test-settle-sampling.py",
    "../Windows/Native/tests/tick_cadence_test.py",
    "Tests/run-sleep-wake-tests.py",
    "Tests/run-window-presence-tests.py",
    "Tests/run-appconfig-migration-tests.py",
    "Tests/run-mirror-permission-routing-tests.py",
)


def run(script):
    return subprocess.run(
        [sys.executable, "-B", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )


with ThreadPoolExecutor(max_workers=4) as pool:
    results = list(zip(SCRIPTS, pool.map(run, SCRIPTS)))

for script, result in results:
    print(f"::group::{script}")
    print(result.stdout, end="")
    print("::endgroup::")

failed = [script for script, result in results if result.returncode != 0]
for script in failed:
    print(f"::error::Headless runner failed: {script}")
sys.exit(1 if failed else 0)

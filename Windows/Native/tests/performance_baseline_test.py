"""Portable source-contract checks for the Windows idle baseline collector.

Run with:
    python3 Windows/Native/tests/performance_baseline_test.py -v

This test does not run Ledge or collect performance data. When pwsh is
installed, it additionally asks PowerShell to parse the script for syntax only.
That optional check is not PowerShell runtime execution of the collector.
"""

from pathlib import Path
import os
import shutil
import subprocess
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "tools" / "measure-idle-baseline.ps1"


class PerformanceBaselineSourceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = SCRIPT.read_text(encoding="utf-8-sig")

    def test_script_exists_and_declares_explicit_process_and_state_inputs(self):
        self.assertTrue(SCRIPT.is_file())
        self.assertIn("[int]$ProcessId", self.source)
        self.assertIn("[string]$StateLabel", self.source)
        self.assertIn("$DurationSeconds = 60", self.source)
        self.assertIn("$Runs = 3", self.source)

    def test_process_id_range_and_snapshot_lifetime_are_safe(self):
        self.assertIn("[ValidateRange(1, [int]::MaxValue)]", self.source)
        self.assertEqual(self.source.count("Get-Process -Id"), 1)
        self.assertIn("finally {", self.source)
        self.assertIn("$process.Dispose()", self.source)
        self.assertIn("processName = $processName", self.source)

    def test_run_timing_is_based_on_post_baseline_stopwatch_and_clamped(self):
        baseline = self.source.index("$initial = Get-ProcessSnapshot")
        stopwatch = self.source.index("$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()")
        self.assertLess(baseline, stopwatch)
        self.assertIn("$remainingSeconds = $DurationSeconds - $stopwatch.Elapsed.TotalSeconds", self.source)
        self.assertIn("[math]::Min($SampleIntervalSeconds * 1000, $remainingSeconds * 1000)", self.source)
        self.assertIn("samples = $samples.ToArray()", self.source)

    def test_process_identity_and_requested_counters_are_sampled(self):
        for expression in (
            "Get-Process -Id $Id",
            ".StartTime",
            ".TotalProcessorTime.TotalSeconds",
            ".PrivateMemorySize64",
            ".HandleCount",
            ".Threads.Count",
            "processStartTimeUtc",
            "processId",
        ):
            self.assertIn(expression, self.source)

    def test_cpu_percent_definitions_are_explicit_and_sleep_is_not_cpu(self):
        self.assertIn("[Environment]::ProcessorCount", self.source)
        self.assertIn("processCpuPercentPerCore", self.source)
        self.assertIn("processCpuPercentMachine", self.source)
        self.assertIn("Start-Sleep", self.source)
        self.assertIn("sleepAccounting", self.source)

    def test_machine_readable_output_and_failure_status_exist(self):
        self.assertIn("ConvertTo-Json", self.source)
        self.assertIn("ledge.windows.idle-baseline.v1", self.source)
        self.assertIn("status = 'failed'", self.source)
        self.assertIn("was reused", self.source)
        self.assertIn("exited or cannot be inspected", self.source)

    def test_collector_does_not_automate_windows_or_kill_processes(self):
        for forbidden in (
            "Stop-Process",
            "Start-Process",
            "SendKeys",
            "Set-Window",
            "Set-ItemProperty",
        ):
            self.assertNotIn(forbidden, self.source)

    @unittest.skipUnless(shutil.which("pwsh"), "pwsh is not installed; source-only checks still run")
    def test_powershell_parser_accepts_script(self):
        command = [
            "pwsh",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            (
                "$path=[Environment]::GetEnvironmentVariable('LEDGE_TEST_SCRIPT'); "
                "$tokens=$null; $errors=$null; "
                "[System.Management.Automation.Language.Parser]::ParseFile("
                "[System.IO.Path]::GetFullPath($path), [ref]$tokens, [ref]$errors) | Out-Null; "
                "if ($errors.Count -ne 0) { $errors | Format-List | Out-String | Write-Error; exit 1 }"
            ),
        ]
        environment = os.environ.copy()
        environment["LEDGE_TEST_SCRIPT"] = str(SCRIPT)
        completed = subprocess.run(command, capture_output=True, text=True, check=False, env=environment)
        self.assertEqual(completed.returncode, 0, completed.stderr or completed.stdout)


if __name__ == "__main__":
    unittest.main()

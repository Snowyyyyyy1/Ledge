#!/usr/bin/env python3
"""Run directly: python3 -B test_coverage.py (standard library only)."""

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

# Avoid accidentally importing the third-party package named coverage.
spec = importlib.util.spec_from_file_location("proxy_coverage", Path(__file__).with_name("coverage.py"))
coverage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(coverage)


def rect(x=0, y=0, width=100, height=100):
    return dict(x=x, y=y, width=width, height=height)


def sample(real=None, cover=None, screen=None, **metadata):
    return dict(screen=screen if screen is not None else rect(),
                cover=cover if cover is not None else rect(),
                real=real if real is not None else rect(), **metadata)


class CoverageTests(unittest.TestCase):
    def exposure(self, value):
        return coverage.analyze_sample(value)["geometric_exposure_area"]

    def test_equal_frames(self):
        self.assertEqual(self.exposure(sample()), 0)

    def test_unequal_sizes_and_vertical_clipping(self):
        result = coverage.analyze_sample(sample(real=rect(-10, -10, 80, 80), cover=rect(20, 20, 20, 30)))
        self.assertEqual(result["visible_real_area"], 4900)
        self.assertEqual(result["covered_real_area"], 600)
        self.assertEqual(result["geometric_exposure_area"], 4300)

    def test_collapse_left_and_right_offscreen_targets(self):
        for direction in (-1, 1):
            with self.subTest(direction=direction):
                # Real window leaves the stationary source cover before proxy moves.
                values = [self.exposure(sample(real=rect(direction * offset)))
                          for offset in (0, 50, 100)]
                self.assertEqual(values, [0, 0, 0])
                # Once the real window is offscreen, moving proxy exposes nothing.
                self.assertEqual(self.exposure(sample(real=rect(direction * 100),
                                                     cover=rect(direction * 50))), 0)

    def test_reveal_from_left_and_right_offscreen_targets(self):
        for direction in (-1, 1):
            with self.subTest(direction=direction):
                # Proxy travels while real window stays at its offscreen location.
                for offset in (100, 50, 0):
                    self.assertEqual(self.exposure(sample(real=rect(direction * 100),
                                                         cover=rect(direction * offset))), 0)
                # Then real window travels beneath a full-screen destination cover.
                for offset in (100, 50, 0):
                    self.assertEqual(self.exposure(sample(real=rect(direction * offset))), 0)

    def test_handoff_transit_can_escape_narrow_cover_both_directions(self):
        screen = rect(width=300, height=100)
        for source, middle, offscreen in ((100, 25, -100), (100, 175, 300)):
            with self.subTest(offscreen=offscreen):
                stationary = rect(source)
                # Same exposed intermediate bounds for collapse and reverse reveal.
                for phase, positions in (("collapse", [source, middle, offscreen]),
                                         ("reveal", [offscreen, middle, source])):
                    values = [self.exposure(sample(real=rect(x), cover=stationary,
                                                  screen=screen, phase=phase)) for x in positions]
                    self.assertEqual(values, [0, 7500, 0])

    def test_disjoint_touching_and_zero_sized(self):
        for cover in (rect(100), rect(width=0), rect(height=0), rect(-100)):
            self.assertEqual(self.exposure(sample(cover=cover)), 10000)
        self.assertEqual(self.exposure(sample(real=rect(width=0))), 0)
        self.assertEqual(self.exposure(sample(real=rect(100))), 0)

    def test_single_offset_monitor_and_array_rejection(self):
        self.assertEqual(self.exposure(sample(screen=rect(-200), real=rect(-175),
                                             cover=rect(-150))), 2500)
        with self.assertRaises(ValueError):
            self.exposure(sample(screen=[rect(), rect(100)]))

    def test_reject_invalid_numbers_and_sizes(self):
        for name in ("screen", "cover", "real"):
            for field in ("x", "y", "width", "height"):
                for invalid in (float("nan"), float("inf"), -float("inf"), True, "1", None, 10**400):
                    value = sample()
                    value[name][field] = invalid
                    with self.subTest(name=name, field=field, invalid=str(invalid)), self.assertRaises(ValueError):
                        coverage.analyze_sample(value)
            for field in ("width", "height"):
                value = sample()
                value[name][field] = -1
                with self.assertRaises(ValueError):
                    coverage.analyze_sample(value)
        for field in ("width", "height"):
            value = sample()
            value["screen"][field] = 0
            with self.assertRaises(ValueError):
                coverage.analyze_sample(value)

    def test_overflow(self):
        for value in (sample(cover=rect(1e308, width=1e308)),
                      sample(screen=rect(width=1e200, height=1e200))):
            with self.assertRaises(ValueError):
                coverage.analyze_sample(value)

    def test_invalid_shape_metadata_and_json(self):
        for value in ([], {}, sample(real={}), sample(phase=1), sample(time=float("nan")),
                      sample(monitors=[])):
            with self.assertRaises(ValueError):
                coverage.analyze_sample(value)
        with self.assertRaisesRegex(ValueError, "line 2"):
            coverage.analyze_jsonl(["\n", "{broken}"])

    def test_summary_and_metadata(self):
        result = coverage.analyze_jsonl(["\n", json.dumps(sample(phase="reveal", time=1.25)),
                                        json.dumps(sample(cover=rect(50)))])
        self.assertEqual(result["schema_version"], 1)
        self.assertFalse(result["pixel_proof"])
        self.assertEqual(result["measurement"], "geometric_exposure")
        self.assertEqual(result["samples"][0]["line"], 2)
        self.assertEqual(result["samples"][0]["phase"], "reveal")
        self.assertEqual(result["samples"][0]["time"], 1.25)
        self.assertEqual(result["summary"], dict(sample_count=2, exposed_sample_count=1,
                                                max_geometric_exposure_area=5000))
        self.assertEqual(coverage.analyze_jsonl([])["summary"]["max_geometric_exposure_area"], 0)

    def test_cli_read_only_and_error(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "samples.jsonl"
            original = json.dumps(sample()) + "\n"
            path.write_text(original, encoding="utf-8")
            command = [sys.executable, "-B", str(Path(coverage.__file__)), str(path)]
            completed = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertEqual(json.loads(completed.stdout)["summary"]["sample_count"], 1)
            self.assertEqual(path.read_text(encoding="utf-8"), original)
            path.write_text('{"screen": NaN}\n', encoding="utf-8")
            completed = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(completed.returncode, 2)
            self.assertEqual(completed.stdout, "")
            self.assertIn("line 1", completed.stderr)
            path.unlink()
            self.assertEqual(subprocess.run(command, capture_output=True).returncode, 2)


if __name__ == "__main__":
    unittest.main()

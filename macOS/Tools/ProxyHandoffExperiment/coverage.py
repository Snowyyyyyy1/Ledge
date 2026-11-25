#!/usr/bin/env python3
"""Screen-clipped rectangular exposure, not pixel proof or eligibility policy.

Input: one JSON object per nonblank line containing screen, cover, and real
rectangles {x, y, width, height}, optionally phase (string) and time (number).
Coordinates must share one axis-aligned coordinate system and unit. Negative
origins are valid; screen dimensions must be positive, other dimensions >= 0.
Only one explicit screen is supported, not monitor arrays or their union.

Exposure = area(real intersect screen) - area(real intersect screen intersect
cover). Treating the entire cover rectangle as opaque is optimistic: shadows,
transparent pixels, z-order, compositor timing, and capture freshness are ignored.
Output schema_version 1 contains per-sample areas and their maximum, in squared
input units. This evaluates recorded bounds, never production eligibility.
"""

import argparse
import json
import math
from pathlib import Path
import sys


RECT_FIELDS = {"x", "y", "width", "height"}


def finite_number(value, label):
    """Reject booleans, numeric strings, non-finite and unrepresentable numbers."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"{label} must be a finite number")
    try:
        result = float(value)
    except (OverflowError, ValueError):
        raise ValueError(f"{label} must be a finite number") from None
    if not math.isfinite(result):
        raise ValueError(f"{label} must be a finite number")
    return result


def rectangle(value, label):
    if not isinstance(value, dict) or set(value) != RECT_FIELDS:
        raise ValueError(f"{label} must be one rectangle with x, y, width, height")
    x, y, width, height = (
        finite_number(value[key], f"{label}.{key}")
        for key in ("x", "y", "width", "height")
    )
    if width < 0 or height < 0 or (label == "screen" and (width == 0 or height == 0)):
        raise ValueError(f"{label} sizes must be {'positive' if label == 'screen' else 'nonnegative'}")
    right, bottom = x + width, y + height
    if not math.isfinite(right) or not math.isfinite(bottom):
        raise ValueError(f"{label} bounds overflow")
    return x, y, right, bottom


def intersection(a, b):
    left, top = max(a[0], b[0]), max(a[1], b[1])
    return left, top, max(left, min(a[2], b[2])), max(top, min(a[3], b[3]))


def area(rect):
    value = (rect[2] - rect[0]) * (rect[3] - rect[1])
    if not math.isfinite(value):
        raise ValueError("computed area overflow")
    return value


def analyze_sample(sample):
    if not isinstance(sample, dict):
        raise ValueError("sample must be an object")
    required = {"screen", "cover", "real"}
    if not required <= sample.keys() or sample.keys() - required - {"phase", "time"}:
        raise ValueError("sample requires screen, cover, real; only phase/time are optional")
    screen = rectangle(sample["screen"], "screen")
    cover = rectangle(sample["cover"], "cover")
    real = rectangle(sample["real"], "real")
    # Validate representability even if the real window is entirely offscreen.
    area(screen)
    visible = intersection(real, screen)
    visible_area = area(visible)
    covered_area = area(intersection(visible, cover))
    result = {
        "visible_real_area": visible_area,
        "covered_real_area": covered_area,
        "geometric_exposure_area": max(0.0, visible_area - covered_area),
    }
    if "phase" in sample:
        if not isinstance(sample["phase"], str):
            raise ValueError("phase must be a string")
        result["phase"] = sample["phase"]
    if "time" in sample:
        result["time"] = finite_number(sample["time"], "time")
    return result


def analyze_jsonl(lines):
    samples = []
    for line_number, line in enumerate(lines, 1):
        if not line.strip():
            continue
        try:
            result = analyze_sample(json.loads(line))
        except (ValueError, OverflowError) as error:
            raise ValueError(f"line {line_number}: {error}") from None
        samples.append({"line": line_number, **result})
    return {
        "schema_version": 1,
        "measurement": "geometric_exposure",
        "pixel_proof": False,
        "assumption": "opaque rectangular cover (optimistic)",
        "limitation": "single explicit screen only; no monitor arrays; shared coordinates required",
        "area_units": "squared input coordinate units",
        "samples": samples,
        "summary": {
            "sample_count": len(samples),
            "exposed_sample_count": sum(s["geometric_exposure_area"] > 0 for s in samples),
            "max_geometric_exposure_area": max(
                (s["geometric_exposure_area"] for s in samples), default=0.0
            ),
        },
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="JSONL file to read (never modified)")
    args = parser.parse_args(argv)
    try:
        with args.input.open(encoding="utf-8") as source:
            report = analyze_jsonl(source)
        output = json.dumps(report, allow_nan=False, indent=2)
    except (OSError, UnicodeError, ValueError) as error:
        print(f"coverage: {error}", file=sys.stderr)
        return 2
    print(output)
    return 0


if __name__ == "__main__":
    sys.exit(main())

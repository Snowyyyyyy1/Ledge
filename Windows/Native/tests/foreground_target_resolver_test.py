#!/usr/bin/env python3
"""Source and behavior contracts for current-foreground target selection."""

from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
HEADER = ROOT / "Windows/Native/ForegroundTargetResolver.h"
SOURCE = ROOT / "Windows/Native/ForegroundTargetResolver.cpp"


class ForegroundTargetResolverTests(unittest.TestCase):
    def test_contract_prefers_direct_capture_and_allows_only_fallback(self) -> None:
        header = HEADER.read_text(encoding="utf-8")
        source = SOURCE.read_text(encoding="utf-8")
        self.assertIn("ForegroundTargetSource::direct", header)
        self.assertIn("ForegroundTargetSource::remembered", source)
        self.assertIn("if (direct.has_value())", source)
        self.assertIn("if (remembered.has_value())", source)
        self.assertIn("revalidate", header)

    def test_behavior_is_direct_first_then_remembered_then_none(self) -> None:
        program = f"""
#include <cstdlib>
#include <iostream>
#include <optional>
#include <utility>
#include "ForegroundTargetResolver.h"

int main() {{
    using ledge::core::ForegroundTarget;
    using ledge::native::ForegroundTargetSource;
    using ledge::native::ResolveForegroundTarget;
    const ForegroundTarget direct{{1, 2, 3, 4}};
    const ForegroundTarget remembered{{5, 6, 7, 8}};
    auto result = ResolveForegroundTarget(direct, remembered);
    if (result.source != ForegroundTargetSource::direct || result.target != direct) return 1;
    result = ResolveForegroundTarget(std::nullopt, remembered);
    if (result.source != ForegroundTargetSource::remembered || result.target != remembered) return 2;
    result = ResolveForegroundTarget(std::nullopt, std::nullopt);
    if (result.source != ForegroundTargetSource::none || result.target.has_value()) return 3;
    return EXIT_SUCCESS;
}}
"""
        with tempfile.TemporaryDirectory(prefix="ledge-foreground-resolver-") as directory:
            cpp = Path(directory) / "resolver_test.cpp"
            executable = Path(directory) / "resolver_test"
            cpp.write_text(program, encoding="utf-8")
            include = ROOT / "Windows/Core/include"
            compiler = ["c++", "-std=c++20", "-Wall", "-Wextra", "-Werror",
                        "-I", str(ROOT / "Windows/Native"), "-I", str(include),
                        str(cpp), str(SOURCE), "-o", str(executable)]
            subprocess.run(compiler, check=True)
            subprocess.run([str(executable)], check=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)

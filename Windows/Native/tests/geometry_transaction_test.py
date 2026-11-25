"""Executable source-extracted regressions for geometry transaction safety.

The native controller cannot execute on macOS without Win32. The helper harness
below compiles the actual production preflight helper with small type/API stubs;
the source-order checks cover the surrounding RepositionStowed transaction.
"""

from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
from controller_source import controller_source




def block(source: str, marker: str) -> str:
    start = source.index(marker)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start : index + 1]
    raise AssertionError(f"unterminated block: {marker}")


def method(source: str, name: str) -> str:
    return block(source, f"WindowController::{name}(")


def run_cpp(source: str) -> None:
    with tempfile.TemporaryDirectory(prefix="ledge-geometry-transaction-") as directory:
        root = Path(directory)
        cpp = root / "transaction_harness.cpp"
        binary = root / "transaction_harness"
        cpp.write_text(source, encoding="utf-8")
        compile_result = subprocess.run(
            ["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror", str(cpp), "-o", str(binary)],
            capture_output=True,
            text=True,
        )
        if compile_result.returncode != 0:
            raise AssertionError(compile_result.stderr)
        subprocess.run([str(binary)], check=True, capture_output=True, text=True)


class GeometryTransactionRegression(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = controller_source()
        cls.reposition = method(cls.source, "RepositionStowed")

    def test_reposition_keeps_candidate_local_until_persist(self):
        self.assertIn("const RECT previousOriginal = originalRect_;", self.reposition)
        self.assertIn("RECT candidateOriginal = previousOriginal;", self.reposition)
        self.assertIn("BuildAcceptedPhysicalRect(previousOriginal, basis, candidateOriginal)", self.reposition)
        self.assertNotIn("originalRect_.right =", self.reposition)
        self.assertNotIn("originalRect_.bottom =", self.reposition)

        publish = self.reposition.index("originalRect_ = candidateOriginal;")
        persist = self.reposition.index("PersistCurrentRescue(nextStowed")
        self.assertLess(publish, persist)
        self.assertEqual(self.reposition.find("originalRect_ =", 0, publish), -1)

        # The candidate is published after geometry and rollback lambdas are
        # prepared, not at the start of the method or during BuildRect.
        self.assertLess(self.reposition.index("BuildRect(stowedOrigin"), publish)
        self.assertLess(self.reposition.index("const auto rollbackRescue"), publish)

    def test_persistence_and_move_failures_restore_the_previous_accepted_size(self):
        persist_failure = self.reposition.index(
            'Log(L"Rescue record update failed; reposition cancelled')
        move_failure = self.reposition.index('MoveTarget(nextStowed, L"reposition")')
        publish = self.reposition.index("originalRect_ = candidateOriginal;")
        rollback_sites = [
            index for index in range(len(self.reposition))
            if self.reposition.startswith("originalRect_ = previousOriginal;", index)
        ]
        self.assertGreaterEqual(len(rollback_sites), 3)
        self.assertTrue(any(index > publish for index in rollback_sites))
        self.assertTrue(any(index < persist_failure for index in rollback_sites))
        self.assertTrue(any(index > move_failure for index in rollback_sites))

    def test_preflight_failure_does_not_mutate_the_original_geometry(self):
        is_valid = block(self.source, "bool IsValidRect(const RECT& rect) noexcept {")
        build_rect = block(self.source, "bool BuildRect(")
        accepted = block(self.source, "bool BuildAcceptedPhysicalRect(")
        harness = textwrap.dedent(
            f"""
            #include <cmath>
            #include <cstdint>
            #include <limits>
            #include <climits>

            using LONG = std::int32_t;
            struct RECT {{ LONG left; LONG top; LONG right; LONG bottom; }};
            namespace ledge::core {{
            struct Point {{ double x; double y; }};
            }}

            {is_valid}
            {build_rect}
            {accepted}

            bool same(const RECT& first, const RECT& second) {{
                return first.left == second.left && first.top == second.top &&
                       first.right == second.right && first.bottom == second.bottom;
            }}

            int main() {{
                const RECT original{{200, 100, 1000, 700}};
                RECT candidate = original;
                const RECT invalidObserved{{0, 0, 0, 600}};
                if (BuildAcceptedPhysicalRect(original, invalidObserved, candidate)) return 1;
                if (!same(candidate, original)) return 2;

                const RECT overflowOriginal{{INT_MAX - 2, 0, INT_MAX - 1, 100}};
                const RECT tooWideObserved{{0, 0, 100, 100}};
                candidate = overflowOriginal;
                if (BuildAcceptedPhysicalRect(overflowOriginal, tooWideObserved, candidate)) return 3;
                if (!same(candidate, overflowOriginal)) return 4;

                const RECT resizedObserved{{0, 0, 1200, 900}};
                candidate = original;
                if (!BuildAcceptedPhysicalRect(original, resizedObserved, candidate)) return 5;
                if (candidate.left != original.left || candidate.top != original.top ||
                    candidate.right - candidate.left != 1200 ||
                    candidate.bottom - candidate.top != 900) return 6;
                return 0;
            }}
            """
        )
        run_cpp(harness)


if __name__ == "__main__":
    unittest.main()

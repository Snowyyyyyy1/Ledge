"""Execute production admission tails with failed-stow ownership injection.

No HWND integration: compile the coordinator's actual stow/edge-stow tail with
controlled controller outcomes. Run directly with Python and a C++20 compiler.
"""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "WindowCoordinator.cpp"


class CoordinatorStowRecoveryTests(unittest.TestCase):
    def test_failed_stow_keeps_live_recovery_owner(self):
        source = SOURCE.read_text(encoding="utf-8")
        tails = {}
        for name, marker in (
            ("Stow", "    for (std::size_t slot = 0;"),
            ("StowIfNearEdge", "    auto entry = CreateEntry(*freeSlot);"),
        ):
            start = source.index(f"bool WindowCoordinator::{name}(")
            end = source.index("\n}", start)
            tails[name] = source[source.index(marker, start):end]

        program = r'''
#include <cstdlib>
#include <memory>
#include <optional>
#include <string>
#include <vector>
using HWND = int;
constexpr std::size_t kMaxRescueSlots = 32;
int mode = 0, creates = 0, destroyed = 0;
template<class... T> void Log(const wchar_t*, T...) {}
struct Surface { void Destroy() { ++destroyed; } };
struct WindowController {
    bool IsStowed() const { return mode == 0 || mode == 2; }
    bool HasCleanupPending() const { return mode == 3; }
    bool Stow(HWND, int, int) { return mode == 0; }
    bool StowIfNearEdge(HWND, int, int, bool) { return mode == 0; }
    static std::optional<int> SnapEdgeForWindow(HWND, HWND, void*) { return 1; }
};
struct Config { bool IsManagedProcessPath(const std::wstring&) { return false; } };
struct Admission { std::wstring imagePath = L"admitted.exe"; int processId = 7, processCreationTime = 9; };
struct Coordinator {
    struct Entry {
        Surface indicator;
        std::unique_ptr<WindowController> controller = std::make_unique<WindowController>();
        std::wstring managedProcessPath;
        bool temporary = false;
    };
    Config config_;
    HWND activeWindow_ = 0, messageWindow_ = 0;
    std::vector<std::unique_ptr<Entry>> entries_;
    int reflows = 0;
    bool IsSlotInUse(std::size_t) { return false; }
    std::unique_ptr<Entry> CreateEntry(std::size_t) {
        ++creates;
        return std::make_unique<Entry>();
    }
    void ReflowIndicators() { ++reflows; }
    bool RunExplicit(HWND target, bool temporaryIfUnmanaged) {
        auto admission = std::make_optional<Admission>();
''' + tails["Stow"] + r'''
    }
    bool RunAutomatic(HWND target) {
        auto admission = std::make_optional<Admission>();
        const std::optional<std::size_t> freeSlot = 0;
''' + tails["StowIfNearEdge"] + r'''
    }
};
int main(int argc, char** argv) {
    if (argc != 3) return 2;
    const int automatic = std::atoi(argv[1]);
    mode = std::atoi(argv[2]);
    {
        {
            creates = destroyed = 0;
            Coordinator c;
            const bool result = automatic ? c.RunAutomatic(42) : c.RunExplicit(42, true);
            if (result != (mode == 0)) return 10 + mode;
            // A failed transaction is not a reason to repeat visible side
            // effects against the same HWND in every remaining rescue slot.
            if (creates != 1) return 20 + mode;
            const bool retained = mode != 1;
            if (c.entries_.size() != (retained ? 1u : 0u)) return 30 + mode;
            if (destroyed != (retained ? 0 : 1)) return 40 + mode;
            if (retained) {
                if (c.reflows != 1 || c.activeWindow_ != 42) return 50 + mode;
                if (c.entries_[0]->managedProcessPath != L"admitted.exe") return 60 + mode;
                if (c.entries_[0]->temporary != !automatic) return 70 + mode;
            }
        }
    }
}
'''
        with tempfile.TemporaryDirectory(prefix="ledge-coordinator-stow-") as directory:
            cpp = Path(directory) / "coordinator.cpp"
            executable = Path(directory) / ("coordinator.exe" if os.name == "nt" else "coordinator")
            cpp.write_text(program, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CXX", "c++"))
            subprocess.run(compiler + ["-std=c++20", "-Wall", "-Wextra", "-Werror",
                                      str(cpp), "-o", str(executable)], check=True)
            for automatic in (0, 1):
                for mode in range(4):
                    with self.subTest(automatic=automatic, mode=mode):
                        self.assertEqual(subprocess.run(
                            [str(executable), str(automatic), str(mode)],
                            check=False).returncode, 0)


if __name__ == "__main__":
    unittest.main()

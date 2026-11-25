"""Portable fault tests for production TaskbarIntent cache methods.

Run: python3 Windows/Native/tests/taskbar_cache_test.py -v
Uses CXX (default c++) and C++20. Extracted methods execute with deterministic
clock, shell-resolution and SRW/event doubles; this is not a Windows/UIA test.
No CMake registration here: the parent owns build integration.
"""

import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "TaskbarIntent.cpp"


def function(source, signature, indent=""):
    start = source.index(signature)
    end = source.index("\n" + indent + "}", start) + len(indent) + 2
    return source[start:end]


PREAMBLE = r'''
#include <atomic>
#include <cassert>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
using ULONGLONG = std::uint64_t;
using DWORD = unsigned;
using HANDLE = void*;
struct POINT { long x, y; };
struct RECT { long left, top, right, bottom; };
struct SRWLOCK { bool available = true; };
static ULONGLONG clockMs = 100;
static int resolutions = 0, wakes = 0;
static std::wstring shellPath = LR"(C:\Old\app.exe)";
static std::function<void()> onResolve;
ULONGLONG GetTickCount64() { return clockMs; }
void SetEvent(HANDLE) { ++wakes; }
bool TryAcquireSRWLockShared(SRWLOCK* lock) { return lock->available; }
void ReleaseSRWLockShared(SRWLOCK*) {}
void AcquireSRWLockExclusive(SRWLOCK*) {}
void ReleaseSRWLockExclusive(SRWLOCK*) {}
bool PtInRect(const RECT* r, POINT p) {
    return p.x >= r->left && p.x < r->right && p.y >= r->top && p.y < r->bottom;
}
constexpr std::size_t kMaxText = 32767;
constexpr ULONGLONG kTtlMs = 750;
bool ResolveAppExecutable(std::wstring_view, std::wstring& out) {
    ++resolutions;
    out = shellPath;
    if (onResolve) onResolve();
    return !out.empty();
}
struct ButtonHit { ULONGLONG observedAtMs = 0; RECT physicalRect{}; };
using Hit = std::shared_ptr<const ButtonHit>;
struct Cache {
    struct State {
        SRWLOCK lock;
        std::vector<Hit> buttons;
        std::vector<RECT> taskbars;
        std::atomic<bool> stopping{false};
        std::atomic<ULONGLONG> generation{0};
        ULONGLONG publishedGeneration = 0;
        struct { HANDLE value = reinterpret_cast<HANDLE>(1); } wake;
        // PRODUCTION_ALIAS_METHODS
        // PRODUCTION_CURRENT
        // PRODUCTION_PUBLISH
    };
    std::shared_ptr<State> state_ = std::make_shared<State>();
    Hit TryHit(POINT) const noexcept;
    bool InTaskbarBounds(POINT) const noexcept;
    void Invalidate() noexcept;
};
'''

CASES = {
    "positive_alias_invalidation": r'''
        cache.state_->ExecutableForApp(L"App.One");
        shellPath = LR"(C:\New\app.exe)";
        cache.Invalidate();
        assert(cache.state_->ExecutableForApp(L"App.One") == shellPath);
        assert(resolutions == 2);
    ''',
    "negative_alias_invalidation": r'''
        shellPath.clear();
        assert(cache.state_->ExecutableForApp(L"App.One").empty());
        shellPath = LR"(C:\New\app.exe)";
        cache.Invalidate();
        assert(cache.state_->ExecutableForApp(L"App.One") == shellPath);
        assert(resolutions == 2);
    ''',
    "invalidation_during_resolution": r'''
        onResolve = [&] { cache.Invalidate(); };
        cache.state_->ExecutableForApp(L"App.One");
        onResolve = {};
        shellPath = LR"(C:\New\app.exe)";
        assert(cache.state_->ExecutableForApp(L"App.One") == shellPath);
        assert(resolutions == 2);
    ''',
    "full_paths_skip_shell": r'''
        for (int i = 0; i < 100; ++i) {
            assert(cache.state_->ExecutableForApp(LR"(C:\Apps\app.exe)") == LR"(C:\Apps\app.exe)");
            assert(cache.state_->ExecutableForApp(LR"(\\server\share\app.exe)") == LR"(\\server\share\app.exe)");
        }
        assert(resolutions == 0);
    ''',
    "positive_alias_ttl": r'''
        cache.state_->ExecutableForApp(L"App.One");
        clockMs += 30000;
        cache.state_->ExecutableForApp(L"App.One");
        assert(resolutions == 1);
        ++clockMs;
        cache.state_->ExecutableForApp(L"App.One");
        assert(resolutions == 2);
    ''',
    "negative_alias_ttl": r'''
        shellPath.clear();
        cache.state_->ExecutableForApp(L"App.One");
        clockMs += 5000;
        cache.state_->ExecutableForApp(L"App.One");
        assert(resolutions == 1);
        ++clockMs;
        shellPath = LR"(C:\New\app.exe)";
        assert(cache.state_->ExecutableForApp(L"App.One") == shellPath);
        assert(resolutions == 2);
    ''',
    "slow_resolution_does_not_extend_ttl": r'''
        onResolve = [] { clockMs += 30001; };
        cache.state_->ExecutableForApp(L"App.One");
        onResolve = {};
        cache.state_->ExecutableForApp(L"App.One");
        assert(resolutions == 2);
    ''',
    "expired_positive_failure_fails_closed": r'''
        cache.state_->ExecutableForApp(L"App.One");
        clockMs += 30001;
        shellPath.clear();
        assert(cache.state_->ExecutableForApp(L"App.One").empty());
    ''',
    "aliases_bounded_and_case_sensitive": r'''
        cache.state_->ExecutableForApp(L"App.One");
        cache.state_->ExecutableForApp(L"app.one");
        assert(resolutions == 2);
        for (int i = 0; i < 100; ++i)
            cache.state_->ExecutableForApp(L"App." + std::to_wstring(i));
        assert(cache.state_->aliases.size() == 64);
    ''',
    "invalidation_rejects_old_publication": r'''
        cache.state_->Publish({hit}, {hit->physicalRect}, 0);
        assert(cache.TryHit({5, 5}));
        auto retained = cache.TryHit({5, 5});
        cache.Invalidate();
        assert(!cache.TryHit({5, 5}));
        assert(!cache.InTaskbarBounds({5, 5}));
        cache.state_->Publish({hit}, {hit->physicalRect}, 0);
        assert(!cache.TryHit({5, 5}));
        cache.state_->Publish({hit}, {hit->physicalRect}, 1);
        assert(cache.TryHit({5, 5}));
        assert(retained->observedAtMs == 100);
        assert(wakes == 1);
    ''',
    "hit_ttl_and_clock_rollback": r'''
        cache.state_->Publish({hit}, {hit->physicalRect}, 0);
        clockMs = 850;
        assert(cache.TryHit({5, 5}));
        clockMs = 851;
        assert(!cache.TryHit({5, 5}));
        clockMs = 99;
        assert(!cache.TryHit({5, 5}));
    ''',
    "overlaps_fail_closed_and_edges_excluded": r'''
        cache.state_->Publish({hit, hit}, {hit->physicalRect}, 0);
        assert(!cache.TryHit({5, 5}));
        cache.state_->Publish({hit}, {hit->physicalRect}, 0);
        assert(cache.TryHit({0, 0}));
        assert(!cache.TryHit({10, 10}));
    ''',
    "lock_contention_and_stop_fail_closed": r'''
        cache.state_->Publish({hit}, {hit->physicalRect}, 0);
        cache.state_->lock.available = false;
        assert(!cache.TryHit({5, 5}));
        assert(!cache.InTaskbarBounds({5, 5}));
        cache.state_->lock.available = true;
        cache.state_->stopping.store(true);
        assert(!cache.TryHit({5, 5}));
        assert(!cache.InTaskbarBounds({5, 5}));
        cache.state_->Publish({}, {}, 0);
        assert(cache.state_->buttons.size() == 1);
    ''',
    "scan_budget_and_generation": r'''
        assert(cache.state_->Current(0, 100));
        clockMs = 850;
        assert(cache.state_->Current(0, 100));
        clockMs = 851;
        assert(!cache.state_->Current(0, 100));
        clockMs = 100;
        cache.Invalidate();
        assert(!cache.state_->Current(0, 100));
        assert(cache.state_->Current(1, 100));
        cache.state_->stopping.store(true);
        assert(!cache.state_->Current(1, 100));
    ''',
}


class TaskbarCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = SOURCE.read_text()
        helpers = "\n".join(function(source, signature) for signature in (
            "bool CleanText(", "bool Fresh(", "bool FreshWithin(", "bool FullPath("))
        aliases_start = source.index("    struct AliasEntry {")
        aliases_end = source.index("    bool Current(", aliases_start)
        harness = PREAMBLE.replace("struct Cache {", helpers + "\nstruct Cache {")
        harness = harness.replace("// PRODUCTION_ALIAS_METHODS", source[aliases_start:aliases_end])
        harness = harness.replace("// PRODUCTION_CURRENT", function(source, "bool Current(", "    "))
        harness = harness.replace("// PRODUCTION_PUBLISH", function(source, "void Publish(", "    "))
        harness += "\n".join(function(source, signature) for signature in (
            "Hit Cache::TryHit(", "bool Cache::InTaskbarBounds(", "void Cache::Invalidate("))
        harness += '\nint main(int argc, char** argv) {\nassert(argc == 2);\nCache cache;\n'
        harness += 'auto hit = std::make_shared<ButtonHit>(ButtonHit{100, {0, 0, 10, 10}});\n'
        for name, body in CASES.items():
            harness += f'if (std::string_view(argv[1]) == "{name}") {{\n{body}\nreturn 0;\n}}\n'
        harness += 'return 2;\n}\n'
        cls.temp = tempfile.TemporaryDirectory(prefix="taskbar_cache_", dir=SOURCE.parent / "tests")
        cls.addClassCleanup(cls.temp.cleanup)
        cpp = Path(cls.temp.name) / "harness.cpp"
        cls.binary = Path(cls.temp.name) / "harness"
        cpp.write_text(harness)
        flags = shlex.split(os.environ.get("CXX", "c++")) + [
            "-std=c++20", "-Wall", "-Wextra", "-Wpedantic", "-Werror"]
        flags += shlex.split(os.environ.get("TASKBAR_CACHE_CXXFLAGS", ""))
        # Explicit syntax pass, followed by the separately executable unit tests.
        subprocess.run(flags + ["-fsyntax-only", str(cpp)], check=True, capture_output=True, text=True)
        subprocess.run(flags + [str(cpp), "-o", str(cls.binary)], check=True, capture_output=True, text=True)


def make_test(name):
    def test(self):
        result = subprocess.run([str(self.binary), name], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
    return test


for case in CASES:
    setattr(TaskbarCacheTests, "test_" + case, make_test(case))

if __name__ == "__main__":
    unittest.main()

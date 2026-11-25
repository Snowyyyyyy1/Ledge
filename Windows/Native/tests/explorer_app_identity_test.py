"""Compile the production AppsFolder resolver against shell doubles.

File Explorer's AppsFolder entry links to a shell folder CLSID, so its taskbar
button never matched its windows. The resolver maps that one AppID to
%WINDIR%\\explorer.exe without a shell call and leaves every other AppID on the
AppsFolder path. This runs the real functions on any host; it does not prove
what the shell returns on a given Windows build (that was measured in a VM).
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SOURCE = (Path(__file__).resolve().parents[1] / "TaskbarIntent.cpp").read_text(encoding="utf-8")


def function(signature):
    start = SOURCE.index(signature)
    opening = SOURCE.index("{", start)
    depth, end = 1, opening + 1
    while depth:
        depth += (SOURCE[end] == "{") - (SOURCE[end] == "}")
        end += 1
    return SOURCE[start:end]


HARNESS = r'''
#include <cassert>
#include <cstddef>
#include <cwchar>
#include <string>
#include <string_view>
using UINT = unsigned;
using HRESULT = long;
using PWSTR = wchar_t*;
constexpr std::size_t MAX_PATH = 260;
constexpr std::size_t kMaxText = 32767;
#define FAILED(hr) ((hr) < 0)
#define IID_PPV_ARGS(p) p
struct PROPERTYKEY {};
constexpr PROPERTYKEY kLinkTargetParsingPath{};
static int shellCalls = 0;
static std::wstring lastParsing;
static const wchar_t* shellTarget = nullptr;
UINT GetWindowsDirectoryW(wchar_t* buffer, UINT size) {
    const wchar_t value[] = L"C:\\Windows";
    const UINT length = static_cast<UINT>(std::wcslen(value));
    if (size <= length) return length + 1;
    std::wcscpy(buffer, value);
    return length;
}
struct IShellItem2 {
    HRESULT GetString(const PROPERTYKEY&, PWSTR* value) {
        if (!shellTarget) return -1;
        *value = const_cast<PWSTR>(shellTarget);
        return 0;
    }
};
template <class T> struct ComPtr {
    T* value = nullptr;
    T object;
    T* operator->() { return value; }
    bool operator!() const { return value == nullptr; }
};
HRESULT SHCreateItemFromParsingName(const wchar_t* parsing, std::nullptr_t, ComPtr<IShellItem2>* item) {
    ++shellCalls;
    lastParsing = parsing;
    item->value = &item->object;
    return 0;
}
void CoTaskMemFree(void*) {}
// PRODUCTION
int main() {
    std::wstring out;
    // The shell would hand back a CLSID for this entry; it must not be asked.
    shellTarget = L"::{52205FD8-5DFB-447D-801A-D0B52F2E83E1}";
    assert(ResolveAppExecutable(L"Microsoft.Windows.Explorer", out));
    assert(out == L"C:\\Windows\\explorer.exe");
    assert(shellCalls == 0);
    // Any other identity still resolves through AppsFolder.
    shellTarget = L"C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    assert(ResolveAppExecutable(L"MSEdge", out));
    assert(out == shellTarget && shellCalls == 1 && lastParsing == L"shell:AppsFolder\\MSEdge");
    // A CLSID target for any other identity stays unresolved.
    shellTarget = L"::{52205FD8-5DFB-447D-801A-D0B52F2E83E1}";
    assert(!ResolveAppExecutable(L"Contoso.Folder", out) && out.empty());
    return 0;
}
'''


class ExplorerAppIdentityTests(unittest.TestCase):
    def test_file_explorer_maps_to_explorer_exe(self):
        compiler = shutil.which("clang++") or shutil.which("g++")
        self.assertIsNotNone(compiler, "A C++ compiler is required")
        production = "\n".join(function(signature) for signature in (
            "bool CleanText(std::wstring_view text) noexcept",
            "bool FullPath(std::wstring_view path) noexcept",
            "bool WindowsExplorerPath(std::wstring& out)",
            "bool ResolveAppExecutable(std::wstring_view appId, std::wstring& out)",
        ))
        with tempfile.TemporaryDirectory(prefix="ledge-explorer-identity-") as directory:
            source = Path(directory) / "test.cpp"
            source.write_text(HARNESS.replace("// PRODUCTION", production))
            binary = Path(directory) / "test"
            subprocess.run([compiler, "-std=c++20", "-Wall", "-Wextra", "-Werror",
                            str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()

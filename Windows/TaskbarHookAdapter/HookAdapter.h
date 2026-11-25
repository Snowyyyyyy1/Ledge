#pragma once
#include "ClickPolicy.h"
#include <windows.h>
#include <cstdint>
namespace ledge::taskbarhook {
struct Click {
    HWND window{};
    DWORD processId{};
    std::uint64_t processCreated{};
    std::uint64_t tick{};
};
// Runs synchronously on Explorer's click thread. Return committed ONLY after
// the exact managed target's action has completed/been irrevocably claimed.
// A timeout, queued message, successful pipe write or mere receipt is NOT a commit.
// Must not throw, block, unload this DLL, or retain shell object pointers.
using Handler = Decision (*)(const Click&, void*) noexcept;
struct Options {
    unsigned bytes{sizeof(Options)};
    unsigned abi{1};
    Handler handler{};
    void* context{};
};
}
extern "C" __declspec(dllexport) DWORD LedgeTaskbarInstall(
    const ledge::taskbarhook::Options* options) noexcept;
// Stops interception immediately. The pinned detour remains pass-through until
// Explorer exits: no live trampoline/DLL unload races and no Explorer restart.
extern "C" __declspec(dllexport) void LedgeTaskbarDisable() noexcept;
extern "C" __declspec(dllexport) BOOL LedgeTaskbarInstalled() noexcept;
// Called by the WH_GETMESSAGE loader on the Explorer taskbar thread.
extern "C" __declspec(dllexport) DWORD LedgeTaskbarInstallDefault() noexcept;
#ifdef LEDGE_HOOK_SELF_TEST
#include "SymbolGate.h"
DWORD InstallFixture(const ledge::taskbarhook::Addresses& addresses,
                     const ledge::taskbarhook::Options& options) noexcept;
#endif

#include "SymbolGate.h"
#include <cstdio>

int wmain(int argc, wchar_t** argv) {
    using namespace ledge::taskbarhook;
    Addresses addresses{};
    std::string reason;
    ResolveFailure failure = ResolveFailure::none;
    if (resolveVerified(nullptr, addresses, reason, &failure) ||
        reason.empty() || failure != ResolveFailure::runtimeValidation) return 1;
    if (resolveVerified(GetModuleHandleW(nullptr), addresses, reason, &failure) ||
        failure != ResolveFailure::revisionMismatch) return 2;
    if (argc == 1) {
        std::puts("symbol gate negative inputs: PASS");
        return 0;
    }
    if (argc != 2) return 3;
    // Offline validation only: map the supplied PE without running DllMain,
    // resolving imports, calling target code or attaching a hook.
    HMODULE module = LoadLibraryExW(argv[1], nullptr, DONT_RESOLVE_DLL_REFERENCES);
    if (!module) {
        std::printf("map failed: %lu\n", GetLastError());
        return 4;
    }
    const bool ok = resolveVerified(module, addresses, reason);
    std::printf("offline mapped-image symbol gate: %s %s\n", ok ? "PASS" : "FAIL", reason.c_str());
    FreeLibrary(module);
    return ok ? 0 : 5;
}

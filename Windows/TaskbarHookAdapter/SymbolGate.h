#pragma once

#ifdef _WIN32
#include <Windows.h>
#else
using HMODULE = void*;
#endif

#include <cstdint>
#include <string>

namespace ledge::taskbarhook {

enum class ResolveFailure : std::uint8_t {
    none = 0,
    runtimeValidation = 1,
    revisionMismatch = 2,
};

struct Addresses {
    void* handleClick{};
    void* getGroupType{};
    void* getNumItems{};
    void* getTaskItem{};
    void* windowGetWindow{};
    void* immersiveGetWindow{};

    const void* groupVtable{};
    const void* windowVtable{};
    const void* immersiveVtable{};
};

// Resolves only an exact offline-verified native x64 or ARM64 Taskbar.dll build. Unknown or
// mismatched images leave out zeroed and return false; no target code runs. On failure,
// failure distinguishes an unreviewed revision from a transient/runtime validation error.
bool resolveVerified(HMODULE module, Addresses& out, std::string& reason,
                     ResolveFailure* failure = nullptr);

} // namespace ledge::taskbarhook

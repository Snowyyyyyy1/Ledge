#pragma once

#include <array>
#include <cstdint>

namespace ledge::taskbarhook {

// Shared storage types for every exact-build manifest. Keeping these outside
// an architecture-specific namespace lets one catalog compile both ARM64 and
// x64 evidence without duplicating or aliasing incompatible types.
struct Function {
    const char* decorated_name;
    std::uint32_t rva;
    std::array<std::uint8_t, 16> prologue;
};

struct Vtable {
    const char* decorated_name;
    std::uint32_t rva;
};

} // namespace ledge::taskbarhook

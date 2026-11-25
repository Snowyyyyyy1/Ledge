#pragma once

#include "VerifiedBuild.h"
#include "VerifiedBuildX64.h"

#include <array>
#include <cstdint>
#include <span>

namespace ledge::taskbarhook {

// One record contains all data required to admit a Taskbar.dll image. New
// Windows builds are added as another record in the matching architecture
// array; no runtime pattern scan or best-effort symbol lookup is allowed.
struct BuildManifest {
    std::uint16_t machine;
    std::uint32_t timestamp;
    std::uint32_t imageSize;
    std::array<std::uint8_t, 32> sha256;
    Function handleClick;
    Function getGroupType;
    Function getNumItems;
    Function getTaskItem;
    Function windowGetWindow;
    Function immersiveGetWindow;
    Vtable groupVtable;
    Vtable windowVtable;
    Vtable immersiveVtable;
};

inline constexpr BuildManifest kArm64_26100_9444 = {
    verified_build_arm64::kMachine,
    verified_build_arm64::kTimestamp,
    verified_build_arm64::kImageSize,
    verified_build_arm64::kSha256,
    verified_build_arm64::kHandleClick,
    verified_build_arm64::kGetGroupType,
    verified_build_arm64::kGetNumItems,
    verified_build_arm64::kGetTaskItem,
    verified_build_arm64::kWindowGetWindow,
    verified_build_arm64::kImmersiveGetWindow,
    verified_build_arm64::kGroupVtable,
    verified_build_arm64::kWindowVtable,
    verified_build_arm64::kImmersiveVtable,
};

inline constexpr BuildManifest kX64_26100_9444 = {
    verified_build_x64::kMachine,
    verified_build_x64::kTimestamp,
    verified_build_x64::kImageSize,
    verified_build_x64::kSha256,
    verified_build_x64::kHandleClick,
    verified_build_x64::kGetGroupType,
    verified_build_x64::kGetNumItems,
    verified_build_x64::kGetTaskItem,
    verified_build_x64::kWindowGetWindow,
    verified_build_x64::kImmersiveGetWindow,
    verified_build_x64::kGroupVtable,
    verified_build_x64::kWindowVtable,
    verified_build_x64::kImmersiveVtable,
};

// Append new exact manifests here after offline symbol/PDB evidence has been
// checked by verify_symbols.py. The runtime selects only this binary's native
// architecture, so x64 and ARM64 never compete for the same loaded image.
inline constexpr std::array<BuildManifest, 1> kArm64Builds = {kArm64_26100_9444};
inline constexpr std::array<BuildManifest, 1> kX64Builds = {kX64_26100_9444};

#if defined(_M_X64)
inline constexpr std::span<const BuildManifest> CurrentBuildManifests() noexcept {
    return kX64Builds;
}
#elif defined(_M_ARM64)
inline constexpr std::span<const BuildManifest> CurrentBuildManifests() noexcept {
    return kArm64Builds;
}
#else
inline constexpr std::span<const BuildManifest> CurrentBuildManifests() noexcept {
    return {};
}
#endif

} // namespace ledge::taskbarhook

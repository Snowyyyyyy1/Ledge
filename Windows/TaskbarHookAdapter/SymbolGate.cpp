#include "SymbolGate.h"

#ifdef _WIN32

#include "VerifiedBuildCatalog.h"

#include <wincrypt.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstddef>
#include <cstring>
#include <limits>
#include <string_view>

namespace ledge::taskbarhook {
namespace {

constexpr DWORD kReadable = PAGE_READONLY | PAGE_READWRITE | PAGE_WRITECOPY |
                            PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE |
                            PAGE_EXECUTE_WRITECOPY;

bool readable(const void* address, std::size_t size) {
    if (!address || size == 0 || size > std::numeric_limits<SIZE_T>::max()) {
        return false;
    }
    MEMORY_BASIC_INFORMATION info{};
    if (VirtualQuery(address, &info, sizeof(info)) != sizeof(info) ||
        info.State != MEM_COMMIT || info.Type != MEM_IMAGE ||
        (info.Protect & (PAGE_GUARD | PAGE_NOACCESS)) != 0 ||
        (info.Protect & kReadable) == 0) {
        return false;
    }
    const auto begin = reinterpret_cast<std::uintptr_t>(address);
    const auto end = begin + size;
    const auto region_end = reinterpret_cast<std::uintptr_t>(info.BaseAddress) + info.RegionSize;
    return end >= begin && end <= region_end;
}

bool imageReadOnly(const void* address, std::size_t size) {
    if (!readable(address, size)) {
        return false;
    }
    MEMORY_BASIC_INFORMATION info{};
    if (VirtualQuery(address, &info, sizeof(info)) != sizeof(info)) {
        return false;
    }
    const DWORD protection = info.Protect & 0xffu;
    return protection == PAGE_READONLY;
}

bool hashFile(const wchar_t* path, std::array<std::uint8_t, 32>& output) {
    HCRYPTPROV provider = 0;
    HCRYPTHASH hash = 0;
    HANDLE file = INVALID_HANDLE_VALUE;
    bool ok = false;
    do {
        if (!CryptAcquireContextW(&provider, nullptr, nullptr, PROV_RSA_AES,
                                  CRYPT_VERIFYCONTEXT)) break;
        if (!CryptCreateHash(provider, CALG_SHA_256, 0, 0, &hash)) break;
        file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE |
                                      FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                            FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) break;
        std::array<std::uint8_t, 64 * 1024> buffer{};
        DWORD read = 0;
        for (;;) {
            if (!ReadFile(file, buffer.data(), static_cast<DWORD>(buffer.size()), &read, nullptr)) break;
            if (read == 0) {
                DWORD length = static_cast<DWORD>(output.size());
                ok = CryptGetHashParam(hash, HP_HASHVAL, output.data(), &length, 0) &&
                     length == output.size();
                break;
            }
            if (!CryptHashData(hash, buffer.data(), read, 0)) break;
        }
    } while (false);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
    if (hash) CryptDestroyHash(hash);
    if (provider) CryptReleaseContext(provider, 0);
    return ok;
}

const IMAGE_SECTION_HEADER* sectionFor(const IMAGE_NT_HEADERS64* nt,
                                       std::uint32_t rva) {
    const auto* sections = IMAGE_FIRST_SECTION(nt);
    for (WORD i = 0; i < nt->FileHeader.NumberOfSections; ++i) {
        const auto& section = sections[i];
        const std::uint64_t size = std::max(section.Misc.VirtualSize,
                                            section.SizeOfRawData);
        const std::uint64_t begin = section.VirtualAddress;
        if (rva >= begin && static_cast<std::uint64_t>(rva) < begin + size) {
            return &section;
        }
    }
    return nullptr;
}

bool functionOk(const std::byte* base, const IMAGE_NT_HEADERS64* nt,
                const Function& function) {
    const auto* section = sectionFor(nt, function.rva);
    if (!section || (section->Characteristics & IMAGE_SCN_MEM_EXECUTE) == 0 ||
        (section->Characteristics & (IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE)) !=
            IMAGE_SCN_MEM_READ ||
        static_cast<std::uint64_t>(function.rva) + function.prologue.size() >
            static_cast<std::uint64_t>(section->VirtualAddress) +
                std::max(section->Misc.VirtualSize, section->SizeOfRawData)) {
        return false;
    }
    const auto* address = base + function.rva;
    return readable(address, function.prologue.size()) &&
           std::memcmp(address, function.prologue.data(), function.prologue.size()) == 0;
}

bool vtableOk(const std::byte* base, const IMAGE_NT_HEADERS64* nt,
              const Vtable& vtable) {
    const auto* section = sectionFor(nt, vtable.rva);
    if (!section || (section->Characteristics & IMAGE_SCN_MEM_READ) == 0 ||
        (section->Characteristics & (IMAGE_SCN_MEM_WRITE | IMAGE_SCN_MEM_EXECUTE)) != 0 ||
        vtable.rva % alignof(void*) != 0) {
        return false;
    }
    return imageReadOnly(base + vtable.rva, sizeof(void*));
}

} // namespace

bool resolveVerified(HMODULE module, Addresses& out, std::string& reason,
                     ResolveFailure* failure) {
    out = {};
    reason.clear();
    if (failure) *failure = ResolveFailure::runtimeValidation;
#if !defined(_M_ARM64) && !defined(_M_X64)
    reason = "this binary has no reviewed native architecture manifest";
    return false;
#endif
    if (!module) {
        reason = "null Taskbar.dll module";
        return false;
    }

    const auto* base = reinterpret_cast<const std::byte*>(module);
    MEMORY_BASIC_INFORMATION moduleInfo{};
    if (VirtualQuery(base, &moduleInfo, sizeof(moduleInfo)) != sizeof(moduleInfo) ||
        moduleInfo.State != MEM_COMMIT || moduleInfo.Type != MEM_IMAGE ||
        moduleInfo.AllocationBase != module) {
        reason = "module is not the allocation base of a committed MEM_IMAGE";
        return false;
    }
    if (!readable(base, sizeof(IMAGE_DOS_HEADER))) {
        reason = "Taskbar.dll DOS header is unreadable";
        return false;
    }
    const auto* dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(base);
    if (dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew < 0 ||
        static_cast<std::uint32_t>(dos->e_lfanew) > 0x100000u ||
        !readable(base + dos->e_lfanew, sizeof(IMAGE_NT_HEADERS64))) {
        reason = "invalid Taskbar.dll DOS header";
        return false;
    }
    const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS64*>(base + dos->e_lfanew);

    if (nt->Signature != IMAGE_NT_SIGNATURE ||
        nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) {
        reason = "invalid Taskbar.dll PE header";
        return false;
    }

    bool identityMatched = false;
    for (const BuildManifest& candidate : CurrentBuildManifests()) {
        if (nt->FileHeader.Machine == candidate.machine &&
            nt->FileHeader.TimeDateStamp == candidate.timestamp &&
            nt->OptionalHeader.SizeOfImage == candidate.imageSize) {
            identityMatched = true;
            break;
        }
    }
    if (!identityMatched) {
        if (failure) *failure = ResolveFailure::revisionMismatch;
        reason = "Taskbar.dll PE identity mismatch";
        return false;
    }

    wchar_t path[32768]{};
    const DWORD pathLength = GetModuleFileNameW(module, path, ARRAYSIZE(path));
    if (pathLength == 0 || pathLength >= ARRAYSIZE(path)) {
        reason = "cannot locate loaded Taskbar.dll on disk";
        return false;
    }
    std::array<std::uint8_t, 32> digest{};
    if (!hashFile(path, digest)) {
        reason = "cannot calculate Taskbar.dll disk SHA-256";
        return false;
    }

    const BuildManifest* manifest = nullptr;
    for (const BuildManifest& candidate : CurrentBuildManifests()) {
        if (nt->FileHeader.Machine == candidate.machine &&
            nt->FileHeader.TimeDateStamp == candidate.timestamp &&
            nt->OptionalHeader.SizeOfImage == candidate.imageSize &&
            digest == candidate.sha256) {
            manifest = &candidate;
            break;
        }
    }
    if (!manifest) {
        if (failure) *failure = ResolveFailure::revisionMismatch;
        reason = "Taskbar.dll disk SHA-256 mismatch";
        return false;
    }

    const auto* sectionTable = IMAGE_FIRST_SECTION(nt);
    const auto sectionTableSize = static_cast<std::size_t>(nt->FileHeader.NumberOfSections) *
                                  sizeof(IMAGE_SECTION_HEADER);
    if (!readable(sectionTable, sectionTableSize)) {
        reason = "Taskbar.dll section table is unreadable";
        return false;
    }
    if (!functionOk(base, nt, manifest->handleClick) ||
        !functionOk(base, nt, manifest->getGroupType) ||
        !functionOk(base, nt, manifest->getNumItems) ||
        !functionOk(base, nt, manifest->getTaskItem) ||
        !functionOk(base, nt, manifest->windowGetWindow) ||
        !functionOk(base, nt, manifest->immersiveGetWindow) ||
        !vtableOk(base, nt, manifest->groupVtable) ||
        !vtableOk(base, nt, manifest->windowVtable) ||
        !vtableOk(base, nt, manifest->immersiveVtable)) {
        if (failure) *failure = ResolveFailure::revisionMismatch;
        reason = "Taskbar.dll function prologue or read-only vtable mismatch";
        return false;
    }

    out.handleClick = const_cast<std::byte*>(base + manifest->handleClick.rva);
    out.getGroupType = const_cast<std::byte*>(base + manifest->getGroupType.rva);
    out.getNumItems = const_cast<std::byte*>(base + manifest->getNumItems.rva);
    out.getTaskItem = const_cast<std::byte*>(base + manifest->getTaskItem.rva);
    out.windowGetWindow = const_cast<std::byte*>(base + manifest->windowGetWindow.rva);
    out.immersiveGetWindow = const_cast<std::byte*>(base + manifest->immersiveGetWindow.rva);
    out.groupVtable = base + manifest->groupVtable.rva;
    out.windowVtable = base + manifest->windowVtable.rva;
    out.immersiveVtable = base + manifest->immersiveVtable.rva;
    if (failure) *failure = ResolveFailure::none;
    return true;
}

} // namespace ledge::taskbarhook

#else

namespace ledge::taskbarhook {
bool resolveVerified(HMODULE, Addresses& out, std::string& reason,
                     ResolveFailure* failure) {
    out = {};
    if (failure) *failure = ResolveFailure::runtimeValidation;
    reason = "TaskbarHookAdapter requires Windows x64 or ARM64 runtime validation";
    return false;
}
} // namespace ledge::taskbarhook

#endif

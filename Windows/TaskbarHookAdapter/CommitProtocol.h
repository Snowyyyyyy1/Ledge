#pragma once

#include <windows.h>

#include <cstdint>

namespace ledge::taskbarhook::ipc {

inline constexpr std::uint32_t kMagic = 0x3147544C; // "LTG1"
inline constexpr std::uint16_t kVersion = 2;
inline constexpr wchar_t kPipeName[] = L"\\\\.\\pipe\\Ledge.TaskbarToggle.v2";
inline constexpr UINT kInstallMessage = WM_APP + 0x5A1;
inline constexpr std::uint32_t kIpcTimeoutMs = 250;

enum class PacketType : std::uint16_t {
    hello = 1,
    challenge = 2,
    request = 3,
    response = 4,
};

enum class RequestKind : std::uint32_t {
    click = 1,
    installStatus = 2,
};

enum class DecisionCode : std::uint32_t {
    passThrough = 0,
    committed = 1,
};

enum class RejectCode : std::uint32_t {
    none = 0,
    malformed = 1,
    unauthorized = 2,
    stale = 3,
    busy = 4,
    internalError = 5,
};

#pragma pack(push, 1)
struct HelloPacket {
    std::uint32_t magic;
    std::uint16_t version;
    std::uint16_t type;
    std::uint32_t size;
    std::uint32_t processId;
    std::uint32_t sessionId;
    std::uint64_t processCreated;
    std::uint8_t clientNonce[16];
    std::uint8_t reserved[4];
};

struct ChallengePacket {
    std::uint32_t magic;
    std::uint16_t version;
    std::uint16_t type;
    std::uint32_t size;
    std::uint8_t challenge[16];
    std::uint8_t reserved[4];
};

struct RequestPacket {
    std::uint32_t magic;
    std::uint16_t version;
    std::uint16_t type;
    std::uint32_t size;
    std::uint8_t challenge[16];
    std::uint64_t sequence;
    std::uint8_t claimNonce[16];
    std::uint64_t window;
    std::uint32_t processId;
    std::uint32_t kind;
    std::uint32_t status;
    std::uint8_t reserved[8];
    std::uint64_t processCreated;
    std::uint64_t tick;
};

struct ResponsePacket {
    std::uint32_t magic;
    std::uint16_t version;
    std::uint16_t type;
    std::uint32_t size;
    std::uint64_t sequence;
    std::uint32_t decision;
    std::uint32_t reject;
    std::uint32_t reserved;
};
#pragma pack(pop)

static_assert(sizeof(HelloPacket) == 48);
static_assert(sizeof(ChallengePacket) == 32);
static_assert(sizeof(RequestPacket) == 96);
static_assert(sizeof(ResponsePacket) == 32);

struct ClickData {
    // Local view only: never transmitted as a pointer. 0=pending, 1=claimed, 2=cancelled.
    volatile LONG* claimState{};
    HWND window{};
    DWORD processId{};
    std::uint64_t processCreated{};
    std::uint64_t tick{};
};

} // namespace ledge::taskbarhook::ipc

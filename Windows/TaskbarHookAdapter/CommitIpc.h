#pragma once

#include "CommitProtocol.h"

#include <atomic>
#include <cstdint>

namespace ledge::taskbarhook::ipc {

enum class Decision {
    passThrough,
    committed,
};

using CommitAction = Decision (*)(const ClickData&, void*) noexcept;
using CommitStatusAction = void (*)(DWORD processId, std::uint64_t processCreated,
                                    DWORD result, void*) noexcept;

class CommitClient final {
public:
    CommitClient() noexcept = default;
    ~CommitClient() noexcept;
    CommitClient(const CommitClient&) = delete;
    CommitClient& operator=(const CommitClient&) = delete;

    bool Connect(const wchar_t* pipeName = kPipeName,
                 std::uint32_t timeoutMs = kIpcTimeoutMs) noexcept;
    Decision Commit(const ClickData& click) noexcept;
    bool ReportInstallStatus(DWORD result) noexcept;
    void Close() noexcept;
    [[nodiscard]] bool connected() const noexcept { return pipe_ != INVALID_HANDLE_VALUE; }

private:
    bool Send(const RequestPacket& request, ResponsePacket& response) noexcept;

    HANDLE pipe_ = INVALID_HANDLE_VALUE;
    HANDLE event_ = nullptr;
    std::uint8_t challenge_[16]{};
    std::uint32_t processId_ = 0;
    std::uint64_t processCreated_ = 0;
    std::uint64_t nextSequence_ = 1;
    std::uint32_t timeoutMs_ = kIpcTimeoutMs;
};

class CommitServer final {
public:
    CommitServer() noexcept = default;
    ~CommitServer() noexcept;
    CommitServer(const CommitServer&) = delete;
    CommitServer& operator=(const CommitServer&) = delete;

    bool Start(const wchar_t* pipeName, CommitAction action,
               CommitStatusAction statusAction, void* context) noexcept;
    void SetExpectedPeer(DWORD processId, std::uint64_t processCreated,
                         DWORD sessionId) noexcept;
    void ClearExpectedPeer() noexcept;
    void Stop() noexcept;
    [[nodiscard]] bool running() const noexcept { return running_.load(std::memory_order_acquire); }

private:
    static DWORD WINAPI ThreadEntry(void* context) noexcept;
    DWORD Run() noexcept;

    wchar_t pipeName_[128]{};
    CommitAction action_ = nullptr;
    CommitStatusAction statusAction_ = nullptr;
    void* context_ = nullptr;
    HANDLE stopEvent_ = nullptr;
    HANDLE thread_ = nullptr;
    std::atomic<HANDLE> activePipe_{INVALID_HANDLE_VALUE};
    std::atomic<DWORD> expectedPeerProcessId_{0};
    std::atomic<std::uint64_t> expectedPeerProcessCreated_{0};
    std::atomic<DWORD> expectedPeerSessionId_{0};
    std::atomic<bool> running_{false};
};

} // namespace ledge::taskbarhook::ipc

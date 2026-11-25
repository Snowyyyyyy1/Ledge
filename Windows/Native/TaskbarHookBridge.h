#pragma once

#include <windows.h>

#include <atomic>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <unordered_map>

#include "../TaskbarHookAdapter/CommitIpc.h"

namespace ledge::native {

class TaskbarHookBridge final {
public:
    static constexpr UINT kCommitMessage = WM_APP + 0x5A2;
    static constexpr WPARAM kCommitCookie = static_cast<WPARAM>(0x4C544731u);
    using MainThreadAction = taskbarhook::ipc::Decision (*)(
        const taskbarhook::ipc::ClickData&, void*) noexcept;

    TaskbarHookBridge() noexcept = default;
    ~TaskbarHookBridge() noexcept;
    TaskbarHookBridge(const TaskbarHookBridge&) = delete;
    TaskbarHookBridge& operator=(const TaskbarHookBridge&) = delete;

    bool Start(HWND messageWindow, const std::filesystem::path& modulePath,
               MainThreadAction action, void* context) noexcept;
    void Refresh(bool force = false) noexcept;
    void Stop() noexcept;
    bool HandleMessage(UINT message, WPARAM wParam, LPARAM lParam) noexcept;
    [[nodiscard]] bool available() const noexcept { return available_; }
    // A verified rejection of this Explorer build permits the public UIA path.
    // Pending bootstrap and transient pipe failures never allow two owners.
    [[nodiscard]] bool rejectedBuild() const noexcept {
        return remoteRevisionRejected_.load(std::memory_order_acquire) &&
            remoteProcessId_.load(std::memory_order_acquire) == explorerProcessId_ &&
            remoteProcessCreated_.load(std::memory_order_acquire) == explorerProcessCreated_;
    }
    [[nodiscard]] bool installed() const noexcept {
        return hook_ != nullptr &&
               remoteInstalled_.load(std::memory_order_acquire) &&
               remoteProcessId_.load(std::memory_order_acquire) == explorerProcessId_ &&
               remoteProcessCreated_.load(std::memory_order_acquire) == explorerProcessCreated_ &&
               server_.running();
    }

private:
    struct Pending {
        std::atomic<long> references{1};
        std::atomic<int> state{0}; // queued=0, executing=1, done=2, cancelled=3
        HANDLE done = nullptr;
        taskbarhook::ipc::ClickData click{};
        taskbarhook::ipc::Decision result = taskbarhook::ipc::Decision::passThrough;
    };

    static taskbarhook::ipc::Decision ServerAction(
        const taskbarhook::ipc::ClickData& click, void* context) noexcept;
    static void ServerStatus(DWORD processId, std::uint64_t processCreated,
                             DWORD result, void* context) noexcept;
    static void AddRef(Pending* pending) noexcept;
    static void Release(Pending* pending) noexcept;
    taskbarhook::ipc::Decision DispatchToMainThread(
        const taskbarhook::ipc::ClickData& click) noexcept;
    bool EnsureServer() noexcept;
    bool PostInstallMessage(DWORD threadId) noexcept;
    void ResetRemoteStatus() noexcept;
    ULONG_PTR NextTokenLocked() noexcept;
    bool ResolveExplorer(DWORD& processId, ULONGLONG& processCreated,
                         DWORD& threadId) const noexcept;

    HWND messageWindow_ = nullptr;
    HMODULE hookModule_ = nullptr;
    HHOOK hook_ = nullptr;
    DWORD explorerProcessId_ = 0;
    DWORD explorerThreadId_ = 0;
    ULONGLONG explorerProcessCreated_ = 0;
    MainThreadAction action_ = nullptr;
    void* actionContext_ = nullptr;
    taskbarhook::ipc::CommitServer server_;
    bool available_ = false;
    bool stopping_ = true;
    ULONGLONG lastBootstrapTick_ = 0;
    ULONGLONG lastIdentityRefreshTick_ = 0;
    std::atomic<bool> remoteInstalled_{false};
    std::atomic<bool> remoteRevisionRejected_{false};
    std::atomic<DWORD> remoteProcessId_{0};
    std::atomic<std::uint64_t> remoteProcessCreated_{0};
    mutable std::mutex pendingMutex_;
    std::unordered_map<ULONG_PTR, Pending*> pending_;
    ULONG_PTR nextToken_ = 1;
};

} // namespace ledge::native

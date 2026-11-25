#include "TaskbarHookBridge.h"

#include <algorithm>
#include <cwchar>
#include <limits>
#include <iterator>
#include <new>

namespace ledge::native {
namespace {

using HookProc = LRESULT (CALLBACK*)(int, WPARAM, LPARAM);
constexpr DWORD kDispatchWaitMs = 400;
constexpr ULONGLONG kBootstrapRetryMs = 500;

HWND TaskbarWindow() noexcept {
    // The semantic hook must be installed on the thread that owns the taskbar,
    // not merely on Explorer's shell-window thread. The latter can be a
    // different UI thread on modern Windows builds.
    HWND taskbar = FindWindowW(L"Shell_TrayWnd", nullptr);
    if (!taskbar) taskbar = FindWindowW(L"Shell_SecondaryTrayWnd", nullptr);
    return taskbar;
}

bool MatchesNativeHostArchitecture(HANDLE explorer) noexcept {
#if defined(_M_ARM64EC)
    return false;
#elif defined(_M_ARM64)
    constexpr USHORT hostMachine = IMAGE_FILE_MACHINE_ARM64;
#elif defined(_M_X64)
    constexpr USHORT hostMachine = IMAGE_FILE_MACHINE_AMD64;
#else
    return false;
#endif
#if !defined(_M_ARM64EC) && (defined(_M_ARM64) || defined(_M_X64))
    using QueryMachine = BOOL (WINAPI*)(HANDLE, USHORT*, USHORT*);
    const HMODULE kernel = GetModuleHandleW(L"kernel32.dll");
    const auto query = kernel ? reinterpret_cast<QueryMachine>(
        GetProcAddress(kernel, "IsWow64Process2")) : nullptr;
    if (!query) return false;
    USHORT ownProcess = 0, ownNative = 0, peerProcess = 0, peerNative = 0;
    // Require native execution on both sides. An emulated x64 host cannot
    // supply an ARM64 Explorer hook, even though both processes are 64-bit.
    return query(GetCurrentProcess(), &ownProcess, &ownNative) &&
        query(explorer, &peerProcess, &peerNative) &&
        ownProcess == IMAGE_FILE_MACHINE_UNKNOWN && ownNative == hostMachine &&
        peerProcess == IMAGE_FILE_MACHINE_UNKNOWN && peerNative == hostMachine;
#endif
}

bool ProcessCreation(DWORD processId, ULONGLONG& created) noexcept {
    created = 0;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE,
                                 FALSE, processId);
    if (!process) return false;
    FILETIME creation{}, exit{}, kernel{}, user{};
    wchar_t image[32768]{}, expected[MAX_PATH]{};
    DWORD imageLength = static_cast<DWORD>(std::size(image));
    DWORD peerSession = 0, ownSession = 0;
    const UINT windowsLength = GetWindowsDirectoryW(expected, MAX_PATH);
    const bool identity = windowsLength > 0 && windowsLength < MAX_PATH &&
        wcscat_s(expected, L"\\explorer.exe") == 0 &&
        QueryFullProcessImageNameW(process, 0, image, &imageLength) &&
        CompareStringOrdinal(image, -1, expected, -1, TRUE) == CSTR_EQUAL &&
        ProcessIdToSessionId(processId, &peerSession) &&
        ProcessIdToSessionId(GetCurrentProcessId(), &ownSession) &&
        peerSession == ownSession && WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
    const bool ok = identity && MatchesNativeHostArchitecture(process) && GetProcessTimes(process, &creation, &exit, &kernel, &user) != FALSE;
    if (ok) {
        created = (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) |
                  creation.dwLowDateTime;
    }
    CloseHandle(process);
    return ok && created != 0;
}

} // namespace

TaskbarHookBridge::~TaskbarHookBridge() noexcept {
    Stop();
}

bool TaskbarHookBridge::Start(HWND messageWindow, const std::filesystem::path& modulePath,
                              MainThreadAction action, void* context) noexcept {
    Stop();
    if (!messageWindow || !action || modulePath.empty()) return false;
    DWORD processId = 0, threadId = 0;
    ULONGLONG processCreated = 0;
    if (!ResolveExplorer(processId, processCreated, threadId)) return false;
    messageWindow_ = messageWindow;
    action_ = action;
    actionContext_ = context;
    {
        std::lock_guard lock(pendingMutex_);
        stopping_ = false;
    }
    ResetRemoteStatus();
    if (!EnsureServer()) {
        // Do not post the Explorer bootstrap message until the server has
        // published a pipe instance. Otherwise a slow worker start can consume
        // the one bootstrap message before the hook DLL can reconnect.
        messageWindow_ = nullptr;
        action_ = nullptr;
        actionContext_ = nullptr;
        {
            std::lock_guard lock(pendingMutex_);
            stopping_ = true;
        }
        return false;
    }
    hookModule_ = LoadLibraryW(modulePath.c_str());
    if (!hookModule_) {
        server_.Stop();
        messageWindow_ = nullptr;
        action_ = nullptr;
        actionContext_ = nullptr;
        available_ = false;
        {
            std::lock_guard lock(pendingMutex_);
            stopping_ = true;
        }
        return false;
    }
    available_ = GetProcAddress(hookModule_, "LedgeTaskbarGetMessageProc") != nullptr;
    if (!available_) {
        // No hook callback means this module cannot be handed to Explorer. It
        // has never crossed a process boundary, so releasing it is safe here.
        FreeLibrary(hookModule_);
        hookModule_ = nullptr;
        server_.Stop();
        messageWindow_ = nullptr;
        action_ = nullptr;
        actionContext_ = nullptr;
        {
            std::lock_guard lock(pendingMutex_);
            stopping_ = true;
        }
        return false;
    }
    Refresh();
    return true;
}

bool TaskbarHookBridge::EnsureServer() noexcept {
    if (server_.running()) return true;
    if (!server_.Start(taskbarhook::ipc::kPipeName, &TaskbarHookBridge::ServerAction,
                       &TaskbarHookBridge::ServerStatus, this)) {
        return false;
    }
    const ULONGLONG deadline = GetTickCount64() + taskbarhook::ipc::kIpcTimeoutMs;
    do {
        if (WaitNamedPipeW(taskbarhook::ipc::kPipeName, 5)) return true;
        // WaitNamedPipe does not wait at all before the first instance exists.
        if (GetLastError() != ERROR_FILE_NOT_FOUND && GetLastError() != ERROR_SEM_TIMEOUT)
            break;
        Sleep(5);
    } while (GetTickCount64() < deadline);
    server_.Stop();
    return false;
}

void TaskbarHookBridge::ResetRemoteStatus() noexcept {
    remoteRevisionRejected_.store(false, std::memory_order_release);
    remoteInstalled_.store(false, std::memory_order_release);
    remoteProcessId_.store(0, std::memory_order_release);
    remoteProcessCreated_.store(0, std::memory_order_release);
}

ULONG_PTR TaskbarHookBridge::NextTokenLocked() noexcept {
    for (;;) {
        const ULONG_PTR token = nextToken_++;
        if (nextToken_ == 0) nextToken_ = 1;
        if (token != 0 && pending_.find(token) == pending_.end()) return token;
    }
}

bool TaskbarHookBridge::PostInstallMessage(DWORD threadId) noexcept {
    return PostThreadMessageW(threadId, taskbarhook::ipc::kInstallMessage, 0, 0) != FALSE;
}

void TaskbarHookBridge::Refresh(bool force) noexcept {
    if (!hookModule_ || !messageWindow_) return;
    const auto identityTick = GetTickCount64();
    // Full path/session/architecture/creation validation is periodic. The
    // commit path still revalidates every claimed window; TaskbarCreated forces
    // this check immediately when Explorer announces a new taskbar.
    if (!force && lastIdentityRefreshTick_ != 0 &&
        identityTick - lastIdentityRefreshTick_ < kBootstrapRetryMs) return;
    lastIdentityRefreshTick_ = identityTick;
    DWORD processId = 0;
    DWORD threadId = 0;
    ULONGLONG processCreated = 0;
    if (!ResolveExplorer(processId, processCreated, threadId)) {
        available_ = false;
        if (hook_) UnhookWindowsHookEx(hook_);
        hook_ = nullptr;
        explorerProcessId_ = explorerThreadId_ = 0;
        explorerProcessCreated_ = 0;
        lastBootstrapTick_ = 0;
        server_.ClearExpectedPeer();
        ResetRemoteStatus();
        return;
    }
    available_ = true;
    DWORD sessionId = 0;
    if (!ProcessIdToSessionId(processId, &sessionId) || !EnsureServer()) {
        if (hook_) UnhookWindowsHookEx(hook_);
        hook_ = nullptr;
        server_.ClearExpectedPeer();
        ResetRemoteStatus();
        return;
    }
    server_.SetExpectedPeer(processId, processCreated, sessionId);
    const bool sameTarget = hook_ && processId == explorerProcessId_ &&
        threadId == explorerThreadId_ && processCreated == explorerProcessCreated_;
    if (!sameTarget) {
        if (hook_) UnhookWindowsHookEx(hook_);
        hook_ = nullptr;
        explorerProcessId_ = processId;
        explorerThreadId_ = threadId;
        explorerProcessCreated_ = processCreated;
        lastBootstrapTick_ = 0;
        ResetRemoteStatus();
    }
    if (hook_ && (installed() || rejectedBuild())) return;
    if (!hook_) {
        auto* proc = reinterpret_cast<HookProc>(GetProcAddress(
            hookModule_, "LedgeTaskbarGetMessageProc"));
        if (!proc) return;
        hook_ = SetWindowsHookExW(WH_GETMESSAGE, proc, hookModule_, threadId);
        if (!hook_) return;
    }
    const ULONGLONG now = GetTickCount64();
    if (lastBootstrapTick_ != 0 && now - lastBootstrapTick_ < kBootstrapRetryMs) return;
    if (!PostInstallMessage(threadId)) {
        UnhookWindowsHookEx(hook_);
        hook_ = nullptr;
        ResetRemoteStatus();
        return;
    }
    lastBootstrapTick_ = now;
}

void TaskbarHookBridge::Stop() noexcept {
    // Close the admission gate before stopping the IPC worker. A worker may be
    // inside DispatchToMainThread between the hook callback and this method;
    // queued requests must be released so CommitServer::Stop cannot wait for a
    // message that the UI thread will no longer dispatch.
    {
        std::lock_guard lock(pendingMutex_);
        stopping_ = true;
        for (auto& entry : pending_) {
            Pending* pending = entry.second;
            int expected = 0;
            if (pending->state.compare_exchange_strong(expected, 3,
                                                       std::memory_order_acq_rel)) {
                SetEvent(pending->done);
            }
            Release(pending); // registry reference
        }
        pending_.clear();
    }
    if (hook_) UnhookWindowsHookEx(hook_);
    hook_ = nullptr;
    explorerProcessId_ = explorerThreadId_ = 0;
    explorerProcessCreated_ = 0;
    lastBootstrapTick_ = 0;
    lastIdentityRefreshTick_ = 0;
    ResetRemoteStatus();
    server_.ClearExpectedPeer();
    server_.Stop();
    // The injected module is intentionally kept loaded until process exit. The
    // target Explorer thread may still be returning through a hook callback.
    hookModule_ = nullptr;
    messageWindow_ = nullptr;
    action_ = nullptr;
    actionContext_ = nullptr;
    available_ = false;
}

bool TaskbarHookBridge::ResolveExplorer(DWORD& processId, ULONGLONG& processCreated,
                                        DWORD& threadId) const noexcept {
    processId = threadId = 0;
    processCreated = 0;
    const HWND taskbar = TaskbarWindow();
    if (!taskbar) return false;
    threadId = GetWindowThreadProcessId(taskbar, &processId);
    return threadId != 0 && processId != 0 && ProcessCreation(processId, processCreated);
}

taskbarhook::ipc::Decision TaskbarHookBridge::ServerAction(
    const taskbarhook::ipc::ClickData& click, void* context) noexcept {
    auto* bridge = static_cast<TaskbarHookBridge*>(context);
    return bridge ? bridge->DispatchToMainThread(click)
                  : taskbarhook::ipc::Decision::passThrough;
}

void TaskbarHookBridge::ServerStatus(DWORD processId, std::uint64_t processCreated,
                                     DWORD result, void* context) noexcept {
    auto* bridge = static_cast<TaskbarHookBridge*>(context);
    if (!bridge) return;
    bridge->remoteRevisionRejected_.store(false, std::memory_order_release);
    bridge->remoteProcessId_.store(processId, std::memory_order_relaxed);
    bridge->remoteProcessCreated_.store(processCreated, std::memory_order_relaxed);
    const bool installed = result == ERROR_SUCCESS || result == ERROR_ALREADY_EXISTS;
    bridge->remoteInstalled_.store(installed, std::memory_order_release);
    bridge->remoteRevisionRejected_.store(result == ERROR_REVISION_MISMATCH, std::memory_order_release);
}

void TaskbarHookBridge::AddRef(Pending* pending) noexcept {
    if (pending) pending->references.fetch_add(1, std::memory_order_relaxed);
}

void TaskbarHookBridge::Release(Pending* pending) noexcept {
    if (!pending) return;
    if (pending->references.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        if (pending->done) CloseHandle(pending->done);
        delete pending;
    }
}

taskbarhook::ipc::Decision TaskbarHookBridge::DispatchToMainThread(
    const taskbarhook::ipc::ClickData& click) noexcept {
    if (!messageWindow_ || !action_) return taskbarhook::ipc::Decision::passThrough;
    auto* pending = new (std::nothrow) Pending;
    if (!pending) return taskbarhook::ipc::Decision::passThrough;
    pending->click = click;
    pending->done = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!pending->done) {
        Release(pending);
        return taskbarhook::ipc::Decision::passThrough;
    }

    ULONG_PTR token = 0;
    {
        std::lock_guard lock(pendingMutex_);
        if (stopping_ || !messageWindow_ || !action_) {
            Release(pending);
            return taskbarhook::ipc::Decision::passThrough;
        }
        token = NextTokenLocked();
        AddRef(pending); // registry reference, released when handled or stopped.
        try {
            pending_.emplace(token, pending);
        } catch (...) {
            Release(pending); // registry reference
            Release(pending); // server reference
            return taskbarhook::ipc::Decision::passThrough;
        }
    }
    if (!PostMessageW(messageWindow_, kCommitMessage, kCommitCookie,
                      static_cast<LPARAM>(token))) {
        std::lock_guard lock(pendingMutex_);
        const auto it = pending_.find(token);
        if (it != pending_.end()) {
            Pending* registered = it->second;
            pending_.erase(it);
            Release(registered);
        }
        Release(pending); // server reference
        return taskbarhook::ipc::Decision::passThrough;
    }

    const DWORD wait = WaitForSingleObject(pending->done, kDispatchWaitMs);
    if (wait != WAIT_OBJECT_0) {
        int expected = 0;
        if (!pending->state.compare_exchange_strong(expected, 3,
                                                    std::memory_order_acq_rel) &&
            expected == 1) {
            // Once the UI thread has started the action, do not claim a
            // pass-through result until it has finished. The main-thread action
            // contract is bounded and noexcept; returning the original action
            // concurrently would be worse than waiting for its committed result.
            (void)WaitForSingleObject(pending->done, INFINITE);
        }
    }
    const auto result = pending->state.load(std::memory_order_acquire) == 2
        ? pending->result : taskbarhook::ipc::Decision::passThrough;
    Release(pending); // server reference
    return result;
}

bool TaskbarHookBridge::HandleMessage(UINT message, WPARAM wParam, LPARAM lParam) noexcept {
    if (message != kCommitMessage || wParam != kCommitCookie || lParam == 0) return false;
    const ULONG_PTR token = static_cast<ULONG_PTR>(lParam);
    Pending* pending = nullptr;
    {
        std::lock_guard lock(pendingMutex_);
        const auto it = pending_.find(token);
        if (it == pending_.end()) return true;
        pending = it->second;
        pending_.erase(it);
    }

    int expected = 0;
    if (!pending->state.compare_exchange_strong(expected, 1, std::memory_order_acq_rel)) {
        Release(pending); // registry reference
        return true;
    }
    pending->result = action_ ? action_(pending->click, actionContext_)
                              : taskbarhook::ipc::Decision::passThrough;
    pending->state.store(2, std::memory_order_release);
    SetEvent(pending->done);
    Release(pending); // registry reference
    return true;
}

} // namespace ledge::native

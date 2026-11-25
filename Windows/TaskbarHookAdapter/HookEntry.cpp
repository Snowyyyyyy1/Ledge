#include "HookAdapter.h"
#include "CommitIpc.h"
#include "ThreadMessageLoader.h"

namespace {
using ledge::taskbarhook::Click;
using ledge::taskbarhook::Decision;
using ledge::taskbarhook::Options;
using ledge::taskbarhook::ipc::ClickData;
using ledge::taskbarhook::ipc::CommitClient;

CommitClient client;
SRWLOCK clientLock = SRWLOCK_INIT;
struct ClientGuard {
    bool acquired = TryAcquireSRWLockExclusive(&clientLock) != FALSE;
    ~ClientGuard() { if (acquired) ReleaseSRWLockExclusive(&clientLock); }
};
Decision CommitFromLedge(const Click& click, void*) noexcept {
    ClientGuard guard;
    if (!guard.acquired) return Decision::passThrough;
    const ClickData data{nullptr, click.window, click.processId, click.processCreated, click.tick};
    return client.Commit(data) == ledge::taskbarhook::ipc::Decision::committed
        ? Decision::committed
        : Decision::passThrough;
}
} // namespace

extern "C" DWORD LedgeTaskbarInstallDefault() noexcept {
    // The DLL is pinned in Explorer by the Detours install. A new LedgeNative
    // process therefore reuses the already mapped image after an update or
    // restart; reconnect on every bootstrap message instead of trusting a
    // process-local "seen" bit or a stale pipe handle.
    ClientGuard guard;
    if (!guard.acquired) return ERROR_BUSY;
    client.Close();
    if (!client.Connect()) return ERROR_PIPE_NOT_CONNECTED;
    DWORD result = ERROR_SUCCESS;
    if (LedgeTaskbarInstalled()) {
        // The hook DLL can outlive the LedgeNative process. Already-installed
        // is still a successful remote bootstrap, so it must be ACKed just like
        // a fresh install; otherwise the new bridge would keep its fallback on.
        result = ERROR_ALREADY_EXISTS;
    } else {
        Options options{};
        options.handler = &CommitFromLedge;
        options.context = nullptr;
        result = LedgeTaskbarInstall(&options);
        if (result == ERROR_ALREADY_EXISTS) result = ERROR_SUCCESS;
    }
    (void)client.ReportInstallStatus(result);
    return result;
}

extern "C" __declspec(dllexport) LRESULT CALLBACK LedgeTaskbarGetMessageProc(
    int code, WPARAM wParam, LPARAM lParam) {
    if (code >= 0 && wParam == PM_REMOVE && lParam != 0) {
        const auto& message = *reinterpret_cast<const MSG*>(lParam);
        if (ledge::taskbarhook::loader::IsInstallMessage(message)) {
            (void)LedgeTaskbarInstallDefault();
        }
    }
    return CallNextHookEx(nullptr, code, wParam, lParam);
}

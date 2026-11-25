#pragma once

#include <windows.h>
#include <memory>
#include <string>
#include <vector>

#include "ledge/taskbar_intent.hpp"

namespace ledge::native::taskbar {

struct WindowIdentity {
    DWORD processId = 0;
    ULONGLONG processCreationTime = 0;
    std::wstring windowAppId;
    std::wstring processAppId;
    std::wstring executablePath;
    // The taskbar can expose more than one button for the same AppID. The
    // caption is only a secondary discriminator; it must never replace the
    // process/AppID identity checks above.
    std::wstring windowTitle;
};

struct ManagedTarget {
    HWND hwnd = nullptr;
    ULONG_PTR sessionToken = 0; // Zero = unmanaged census competitor; never dispatch.
    bool isStowed = false;
    bool isExpanded = false;
    WindowIdentity identity;
};

// A rotation cursor is valid only for the exact managed session that was
// toggled. HWND values can be reused after a window is destroyed, so a bare
// HWND is not a safe cursor identity.
struct RotationCursor {
    HWND hwnd = nullptr;
    ULONG_PTR sessionToken = 0;
};

struct ButtonHit {
    HWND taskbar = nullptr;
    DWORD taskbarProcessId = 0;
    ULONGLONG taskbarProcessCreationTime = 0;
    ULONGLONG observedAtMs = 0; // GetTickCount64, before the UIA observation.
    RECT physicalRect{};
    std::wstring automationId;
    // UIA Name is normally the window caption for an ungrouped task button.
    // It may be empty or group-level text, so MatchManaged treats it as an
    // optional disambiguator and fails closed when it is not decisive.
    std::wstring name;
    // Taskbar buttons carry the shell's app identity, not the process path:
    // a desktop app that declares its own AppUserModelID (or is pinned from a
    // shortcut that does) exposes an opaque token where a path-less app
    // exposes its executable. The shell resolves that token for shell:AppsFolder,
    // so the worker stores the target executable it found there. Empty means
    // "not resolvable"; it never means "any executable".
    std::wstring executablePath;
};

// Allocated by the worker; contains no COM interfaces. Retention does not extend TTL.
using Hit = std::shared_ptr<const ButtonHit>;

enum class MatchKind { NoMatch, UnknownIdentity, Ambiguous, UniqueCandidate };

struct MatchResult {
    MatchKind kind = MatchKind::NoMatch;
    HWND hwnd = nullptr;
    ULONG_PTR sessionToken = 0;
    core::TaskbarToggleAction action = core::TaskbarToggleAction::none;
};

enum class StopResult { Stopped, WorkerStillExiting };

class Cache final {
public:
    Cache();
    ~Cache();
    Cache(const Cache&) = delete;
    Cache& operator=(const Cache&) = delete;

    // Main-thread lifecycle. One successful Start per instance. True means launched,
    // not ready. UIA/setup failure leaves no hits. At most one worker process-wide.
    bool Start();

    // Hook-safe: nonblocking SRW try-lock, bounded scan, no UIA or identity queries.
    // Use physical screen coordinates. Null means unavailable, stale, or ambiguous,
    // NOT proof that the pointer is outside the taskbar. Owner must remain alive.
    Hit TryHit(POINT physicalScreenPoint) const noexcept;

    // Hook-safe diagnostic/census-work hint: true inside a taskbar window rect
    // observed by the last complete scan. Never implies a hit or authorizes an
    // action. May enable a census for an auto-hide bar overlaying the work area;
    // diagnostics also use it to distinguish taskbar clicks from desktop clicks.
    bool InTaskbarBounds(POINT physicalScreenPoint) const noexcept;

    // Main thread. While false the worker sleeps until woken instead of
    // polling Explorer four times a second. A rising edge wakes the worker
    // for an immediate scan; it does not invalidate the published snapshot.
    void SetDemand(bool demanded) noexcept;

    // Main calls on Explorer restart, display/DPI/layout changes. Rejects old scans
    // and invalidates worker-owned shell identity aliases before their next use.
    // Already returned hits still require main's event/session revalidation.
    void Invalidate() noexcept;

    // Disables hits immediately. Wait clamped to 1000 ms (including INFINITE).
    // A hung COM call may outlive Cache, holding only its own shared state. No join,
    // callbacks, main HWND, or caller metadata. Do not unload this module's code
    // while WorkerStillExiting. Another worker cannot start until it actually exits.
    StopResult Stop(DWORD waitMs = 250) noexcept;

private:
    struct State;
    std::shared_ptr<State> state_;
};

// Call outside hooks/latency-sensitive callbacks, on a COM-initialized thread.
// Queries can block. S_OK includes genuinely absent AppIDs, not query failures.
// On failure out is empty; caller must not admit partial identity metadata.
HRESULT QueryWindowIdentity(HWND hwnd, WindowIdentity& out);

// No COM/process/window queries, allocation, or mutation. Rejects hits older than
// 750 ms. Missing metadata fails closed. AppIDs are ordinal case-sensitive; full
// DOS/UNC executable paths compare ordinal case-insensitive, without normalization.
// Include unmanaged census entries with sessionToken == 0: they count toward
// ambiguity but cannot be returned as UniqueCandidate. A sole unmanaged match
// returns NoMatch with no HWND/token. Invalid identity metadata still fails closed.
// UniqueCandidate is a target selected after all matching windows have been
// considered. For a managed group, the selector prefers the sole expanded
// target, otherwise it advances from preferredTarget; unmanaged competitors and
// multiple expanded targets remain ambiguous. Main must still revalidate
// HWND/session/process before acting. No foreground fallback is implied.
MatchResult MatchManaged(const ButtonHit& hit,
                         const std::vector<ManagedTarget>& targets,
                         RotationCursor preferredTarget = {}) noexcept;

} // namespace ledge::native::taskbar

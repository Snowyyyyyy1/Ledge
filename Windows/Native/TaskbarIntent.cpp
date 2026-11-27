#include "TaskbarIntent.h"

#include <objbase.h>
#include <oleauto.h>
#include <UIAutomation.h>
#include <appmodel.h>
#include <propkey.h>
#include <propsys.h>
#include <propvarutil.h>
#include <shellapi.h>
#include <shobjidl_core.h>
#include <wrl/client.h>
#include <process.h>

#include <atomic>
#include <cwchar>
#include <new>
#include <iterator>
#include <string_view>
#include <utility>

// Keep this translation unit independently linkable in the MSVC/clang-cl build.
#ifdef _MSC_VER
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "propsys.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "uuid.lib")
#endif

namespace ledge::native::taskbar {
namespace {
using Microsoft::WRL::ComPtr;
// Hits stay usable for kTtlMs, so a 400 ms period still leaves every published
// button fresh until the next scan lands. Each scan costs Explorer about as
// much CPU as Ledge, so the period is as long as that margin allows.
constexpr DWORD kPollMs = 400;
constexpr ULONGLONG kTtlMs = 750;
constexpr std::size_t kMaxText = 32767;
constexpr std::size_t kMaxButtons = 128;
std::atomic<bool> workerActive{false};

struct Handle {
    HANDLE value = nullptr;
    ~Handle() { if (value) CloseHandle(value); }
};

struct Bstr {
    BSTR value = nullptr;
    ~Bstr() { SysFreeString(value); }
};

struct Variant {
    PROPVARIANT value{};
    ~Variant() { PropVariantClear(&value); }
};

bool CleanText(std::wstring_view text) noexcept {
    if (text.empty() || text.size() > kMaxText) return false;
    for (wchar_t c : text) if (c < L' ' || c == 0x7f) return false;
    return true;
}

bool Fresh(ULONGLONG observed, ULONGLONG now) noexcept {
    return now >= observed && now - observed <= kTtlMs;
}

bool SamePath(std::wstring_view a, std::wstring_view b) noexcept {
    return a.size() == b.size() && !a.empty() && a.size() <= kMaxText &&
        CompareStringOrdinal(a.data(), static_cast<int>(a.size()),
                             b.data(), static_cast<int>(b.size()), TRUE) == CSTR_EQUAL;
}

bool FreshWithin(ULONGLONG observed, ULONGLONG now, ULONGLONG lifetime) noexcept {
    return now >= observed && now - observed <= lifetime;
}

// Every taskbar button AutomationId carries the shell's app identity behind
// this prefix. It is the AppUserModelID for packaged apps, for desktop apps
// that declare one, and the executable path for desktop apps that do not.
constexpr std::wstring_view kAppIdPrefix = L"Appid: ";

// PKEY_Link_TargetParsingPath: "System.Link.TargetParsingPath".
constexpr PROPERTYKEY kLinkTargetParsingPath = {
    {0xb9b4b3fc, 0x2b51, 0x4a42, {0xb5, 0xd8, 0x32, 0x41, 0x46, 0xaf, 0xcf, 0x25}}, 2};

bool FullPath(std::wstring_view path) noexcept {
    if (!CleanText(path)) return false;
    const bool drive = path.size() > 3 &&
        ((path[0] >= L'A' && path[0] <= L'Z') ||
         (path[0] >= L'a' && path[0] <= L'z')) && path[1] == L':' && path[2] == L'\\';
    const bool unc = path.size() > 4 && path.substr(0, 2) == L"\\\\";
    if (!drive && !unc) return false;
    std::size_t start = drive ? 3 : 2;
    unsigned components = 0;
    for (std::size_t i = start; i <= path.size(); ++i) {
        if (i < path.size() && path[i] != L'\\') {
            if (path[i] == L'/' || path[i] == L':' || path[i] == L'"' ||
                path[i] == L'*' || path[i] == L'?' || path[i] == L'|') return false;
            continue;
        }
        const auto part = path.substr(start, i - start);
        if (part.empty() || part == L"." || part == L".." ||
            part.back() == L' ' || part.back() == L'.') return false;
        ++components;
        start = i + 1;
    }
    return drive || components >= 3; // UNC must include server, share, and file.
}

// %WINDIR%\explorer.exe: the taskbar's own process, and the one that owns
// File Explorer windows.
bool WindowsExplorerPath(std::wstring& out) {
    wchar_t directory[MAX_PATH]{};
    const UINT length = GetWindowsDirectoryW(directory, MAX_PATH);
    if (length == 0 || length >= MAX_PATH) return false;
    out.assign(directory, length);
    out.append(L"\\explorer.exe");
    return true;
}

// The shell's AppsFolder namespace resolves an app identity to the item the
// taskbar button represents; its link target is the executable that identity
// launches. This is the documented way to turn an opaque identity token into
// the process that owns the window, and it is the only reason a pinned or
// self-declared desktop app can be matched at all.
bool ResolveAppExecutable(std::wstring_view appId, std::wstring& out) {
    out.clear();
    if (!CleanText(appId)) return false;
    // File Explorer's AppsFolder entry links to a shell folder CLSID, not an
    // executable, so its windows never matched their own taskbar button
    // (measured in a Windows 11 VM).
    if (appId == L"Microsoft.Windows.Explorer") return WindowsExplorerPath(out);
    std::wstring parsing(L"shell:AppsFolder\\");
    parsing.append(appId);
    ComPtr<IShellItem2> item;
    if (FAILED(SHCreateItemFromParsingName(parsing.c_str(), nullptr,
                                           IID_PPV_ARGS(&item))) || !item) {
        return false;
    }
    PWSTR value = nullptr;
    if (FAILED(item->GetString(kLinkTargetParsingPath, &value)) || !value) return false;
    std::wstring candidate(value);
    CoTaskMemFree(value);
    // A packaged app resolves to a package-relative path and a few entries
    // resolve to a shell CLSID. Neither is an executable this process owns, so
    // the candidate is only kept when it is a full DOS/UNC path.
    if (!FullPath(candidate)) return false;
    out = std::move(candidate);
    return true;
}

HRESULT ProcessInfo(HANDLE process, ULONGLONG& created, std::wstring& path) {
    FILETIME creation{}, exit{}, kernel{}, user{};
    if (!GetProcessTimes(process, &creation, &exit, &kernel, &user))
        return HRESULT_FROM_WIN32(GetLastError());
    created = (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) |
              creation.dwLowDateTime;
    std::size_t capacity = MAX_PATH;
    std::wstring buffer;
    for (;;) {
        buffer.assign(capacity, L'\0');
        DWORD length = static_cast<DWORD>(buffer.size());
        if (QueryFullProcessImageNameW(process, 0, buffer.data(), &length)) {
            buffer.resize(length);
            break;
        }
        const DWORD error = GetLastError();
        if (error != ERROR_INSUFFICIENT_BUFFER || capacity >= kMaxText + 1) {
            return HRESULT_FROM_WIN32(error);
        }
        capacity = (capacity * 2 < kMaxText + 1) ? capacity * 2 : (kMaxText + 1);
    }
    if (!FullPath(buffer) || created == 0) return E_FAIL;
    path = std::move(buffer);
    return S_OK;
}

struct TaskbarRoot {
    HWND hwnd = nullptr;
    DWORD pid = 0;
    ULONGLONG created = 0;
    RECT rect{};
};

bool TaskbarClass(HWND hwnd) noexcept {
    wchar_t name[64]{};
    return GetClassNameW(hwnd, name, 64) &&
        (wcscmp(name, L"Shell_TrayWnd") == 0 ||
         wcscmp(name, L"Shell_SecondaryTrayWnd") == 0);
}

bool ReadRoot(HWND hwnd, TaskbarRoot& root) {
    if (!TaskbarClass(hwnd) || !IsWindowVisible(hwnd)) return false;
    DWORD pid = 0;
    if (!GetWindowThreadProcessId(hwnd, &pid) || pid == 0) return false;
    Handle process{OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)};
    std::wstring image;
    ULONGLONG created = 0;
    if (!process.value || FAILED(ProcessInfo(process.value, created, image))) return false;
    std::wstring explorer;
    if (!WindowsExplorerPath(explorer) || !SamePath(image, explorer)) return false;
    RECT rect{};
    DWORD after = 0;
    if (!GetWindowRect(hwnd, &rect) || IsRectEmpty(&rect) ||
        !GetWindowThreadProcessId(hwnd, &after) || after != pid) return false;
    root = {hwnd, pid, created, rect};
    return true;
}

bool SameRoot(const TaskbarRoot& a, const TaskbarRoot& b) noexcept {
    return a.hwnd == b.hwnd && a.pid == b.pid && a.created == b.created &&
           EqualRect(&a.rect, &b.rect);
}
} // namespace

HRESULT QueryWindowIdentity(HWND hwnd, WindowIdentity& out) {
    out = {};
    if (!hwnd || !IsWindow(hwnd)) return E_INVALIDARG;
    try {
        WindowIdentity result;
        if (!GetWindowThreadProcessId(hwnd, &result.processId) || !result.processId)
            return E_FAIL;
        wchar_t stackTitle[512]{};
        int titleLength = GetWindowTextW(hwnd, stackTitle, static_cast<int>(std::size(stackTitle)));
        if (titleLength < 0) return E_FAIL;
        if (static_cast<std::size_t>(titleLength) + 1 < std::size(stackTitle)) {
            result.windowTitle.assign(stackTitle, static_cast<std::size_t>(titleLength));
        } else {
            std::size_t capacity = 1024;
            for (;;) {
                std::wstring titleBuffer(capacity, L'\0');
                titleLength = GetWindowTextW(hwnd, titleBuffer.data(), static_cast<int>(titleBuffer.size()));
                if (titleLength < 0 || static_cast<std::size_t>(titleLength) > kMaxText) return E_FAIL;
                if (static_cast<std::size_t>(titleLength) + 1 < titleBuffer.size() ||
                    capacity >= kMaxText + 1) {
                    titleBuffer.resize(static_cast<std::size_t>(titleLength));
                    result.windowTitle = std::move(titleBuffer);
                    break;
                }
                capacity = (capacity * 2 < kMaxText + 1) ? capacity * 2 : (kMaxText + 1);
            }
        }
        if (!result.windowTitle.empty() && !CleanText(result.windowTitle)) return E_FAIL;
        Handle process{OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, result.processId)};
        if (!process.value) return HRESULT_FROM_WIN32(GetLastError());
        HRESULT hr = ProcessInfo(process.value, result.processCreationTime, result.executablePath);
        if (FAILED(hr)) return hr;

        ComPtr<IPropertyStore> store;
        hr = SHGetPropertyStoreForWindow(hwnd, IID_PPV_ARGS(&store));
        if (FAILED(hr)) return hr;
        Variant property;
        hr = store->GetValue(PKEY_AppUserModel_ID, &property.value);
        if (FAILED(hr)) return hr;
        if (property.value.vt == VT_LPWSTR && property.value.pwszVal) {
            const auto length = wcsnlen(property.value.pwszVal, kMaxText + 1);
            if (length > kMaxText) return E_FAIL;
            result.windowAppId.assign(property.value.pwszVal, length);
            if (!result.windowAppId.empty() && !CleanText(result.windowAppId)) return E_FAIL;
        } else if (property.value.vt != VT_EMPTY && property.value.vt != VT_NULL) {
            return E_FAIL;
        }

        UINT32 length = 0;
        LONG error = GetApplicationUserModelId(process.value, &length, nullptr);
        if (error != APPMODEL_ERROR_NO_APPLICATION) {
            if (error != ERROR_INSUFFICIENT_BUFFER || length < 2 || length > kMaxText + 1)
                return error == ERROR_SUCCESS ? E_FAIL : HRESULT_FROM_WIN32(error);
            std::wstring appId(length, L'\0');
            error = GetApplicationUserModelId(process.value, &length, appId.data());
            if (error != ERROR_SUCCESS) return HRESULT_FROM_WIN32(error);
            if (length < 2 || length > appId.size() || appId[length - 1] != L'\0') return E_FAIL;
            appId.resize(length - 1);
            if (!CleanText(appId)) return E_FAIL;
            result.processAppId = std::move(appId);
        }
        DWORD after = 0, exitCode = 0;
        if (!IsWindow(hwnd) || !GetWindowThreadProcessId(hwnd, &after) ||
            after != result.processId || !GetExitCodeProcess(process.value, &exitCode) ||
            exitCode != STILL_ACTIVE) return E_FAIL;
        out = std::move(result);
        return S_OK;
    } catch (const std::bad_alloc&) {
        return E_OUTOFMEMORY;
    }
}

MatchResult MatchManaged(const ButtonHit& hit,
                         const std::vector<ManagedTarget>& targets,
                         RotationCursor preferredTarget) noexcept {
    constexpr std::wstring_view prefix = kAppIdPrefix;
    const std::wstring_view id = hit.automationId;
    if (!Fresh(hit.observedAtMs, GetTickCount64()) || id.substr(0, prefix.size()) != prefix)
        return {MatchKind::UnknownIdentity};
    if (!hit.name.empty() && !CleanText(hit.name)) return {MatchKind::UnknownIdentity};
    const auto key = id.substr(prefix.size());
    if (!CleanText(key)) return {MatchKind::UnknownIdentity};
    const bool isPath = FullPath(key);
    // Path-looking but unsupported IDs must not be reinterpreted as AppIDs.
    if (!isPath && key.find_first_of(L"\\/:") != std::wstring_view::npos)
        return {MatchKind::UnknownIdentity};
    // The worker resolved this button's app identity through the shell's
    // AppsFolder namespace when that was possible. An exact executable match
    // is the only way a pinned or self-declared desktop app can be recognized,
    // and an unresolved identity stays unresolved instead of matching widely.
    const std::wstring_view shellTarget =
        FullPath(hit.executablePath) ? std::wstring_view(hit.executablePath)
                                     : std::wstring_view{};
    const ManagedTarget* candidate = nullptr;
    const ManagedTarget* firstCandidate = nullptr;
    const ManagedTarget* titledCandidate = nullptr;
    const ManagedTarget* expandedCandidate = nullptr;
    const ManagedTarget* preferredCandidate = nullptr;
    const ManagedTarget* candidateAfterPreferred = nullptr;
    unsigned candidates = 0;
    unsigned titledCandidates = 0;
    unsigned expandedCandidates = 0;
    bool hasUnmanagedCandidate = false;
    bool preferredSeen = false;
    for (const auto& target : targets) {
        const auto& identity = target.identity;
        if (!target.hwnd || !identity.processId ||
            !identity.processCreationTime || !FullPath(identity.executablePath) ||
            (!identity.windowAppId.empty() && !CleanText(identity.windowAppId)) ||
            (!identity.processAppId.empty() && !CleanText(identity.processAppId)) ||
            (!identity.windowTitle.empty() && !CleanText(identity.windowTitle)))
            return {MatchKind::UnknownIdentity};
        const auto& appId = identity.windowAppId.empty() ? identity.processAppId : identity.windowAppId;
        const bool matches = (!appId.empty() && key == appId) ||
            (isPath && SamePath(key, identity.executablePath)) ||
            (!shellTarget.empty() && SamePath(shellTarget, identity.executablePath));
        if (!matches) continue;
        // Every matching window competes, including unmanaged census entries.
        // Do not let input order or dispatch eligibility hide a grouped sibling.
        ++candidates;
        if (!candidate) {
            candidate = &target;
            firstCandidate = &target;
        }
        if (target.sessionToken == 0) {
            hasUnmanagedCandidate = true;
        } else {
            const auto action = core::taskbarToggleAction(
                true, target.isStowed, target.isExpanded);
            if (action == core::TaskbarToggleAction::collapse) {
                ++expandedCandidates;
                expandedCandidate = &target;
            }
            if (target.hwnd == preferredTarget.hwnd &&
                target.sessionToken == preferredTarget.sessionToken) {
                preferredCandidate = &target;
                preferredSeen = true;
            } else if (preferredSeen && !candidateAfterPreferred) {
                candidateAfterPreferred = &target;
            }
        }
        if (!hit.name.empty() && !identity.windowTitle.empty() &&
            hit.name == identity.windowTitle) {
            ++titledCandidates;
            titledCandidate = &target;
        }
    }
    // Windows can render separate task buttons with the same AppID. When the
    // UIA name is an exact caption, prefer that button-specific evidence over
    // the broad AppID match. This keeps an unmanaged sibling from authorizing
    // a managed one, while still supporting a single-window/group-level button
    // whose name is not a caption.
    if (titledCandidates == 1) {
        if (!titledCandidate || !titledCandidate->sessionToken)
            return {MatchKind::NoMatch};
        return {MatchKind::UniqueCandidate, titledCandidate->hwnd,
                titledCandidate->sessionToken,
                core::taskbarToggleAction(true, titledCandidate->isStowed,
                                           titledCandidate->isExpanded)};
    }
    if (candidates == 0) return {MatchKind::NoMatch};
    if (candidates > 1) {
        // A grouped taskbar button has no title-level identity. Match the
        // macOS Dock toggle contract: an already expanded managed target owns
        // the collapse; otherwise use the stable cursor to rotate through
        // managed stowed targets. An unmanaged sibling keeps the group
        // ambiguous and must never be swallowed by Ledge.
        if (hasUnmanagedCandidate) return {MatchKind::Ambiguous};
        if (expandedCandidates > 1) return {MatchKind::Ambiguous};
        if (expandedCandidates == 1) candidate = expandedCandidate;
        else if (preferredCandidate) {
            candidate = candidateAfterPreferred ? candidateAfterPreferred : firstCandidate;
        }
    }
    if (!candidate || !candidate->sessionToken) return {MatchKind::NoMatch};
    return {MatchKind::UniqueCandidate, candidate->hwnd, candidate->sessionToken,
            core::taskbarToggleAction(true, candidate->isStowed,
                                       candidate->isExpanded)};
}

struct Cache::State {
    SRWLOCK lock = SRWLOCK_INIT;
    std::vector<Hit> buttons;
    // Window rects of the taskbars this snapshot was built from. A diagnostic
    // and census-work hint only; never authorizes a managed-window action.
    std::vector<RECT> taskbars;
    std::atomic<bool> stopping{true};
    std::atomic<bool> demanded{false};
    std::atomic<ULONGLONG> generation{0};
    ULONGLONG publishedGeneration = 0; // protected by lock
    Handle wake{CreateEventW(nullptr, FALSE, FALSE, nullptr)};
    Handle thread; // main writes; worker never reads it

    // Worker-only. A taskbar button's identity token rarely changes, but the
    // scan runs four times a second, so resolved identities are kept here
    // instead of querying the shell namespace for every scan. An unresolved
    // identity is retried sooner than a resolved one: installation is what
    // changes the answer, and a transient shell failure must not stick.
    struct AliasEntry {
        std::wstring appId;
        std::wstring executablePath; // empty = the shell could not resolve it
        ULONGLONG resolvedAt = 0;
    };
    std::vector<AliasEntry> aliases;
    ULONGLONG aliasesGeneration = 0;

    std::wstring ExecutableForApp(std::wstring_view appId) {
        // An invalidated button must not get a new observation timestamp while
        // retaining its old shell-to-executable identity. Only the worker owns
        // aliases; loading the generation before resolution also rejects a
        // resolver result that completes across an invalidation.
        const auto currentGeneration = generation.load();
        if (aliasesGeneration != currentGeneration) {
            aliases.clear();
            aliasesGeneration = currentGeneration;
        }
        // Path-based buttons already carry the exact identity MatchManaged
        // compares. Resolving them through AppsFolder adds blocking shell work
        // without supplying any additional identity evidence.
        if (FullPath(appId)) return std::wstring(appId);
        constexpr ULONGLONG kResolvedTtlMs = 30000;
        constexpr ULONGLONG kUnresolvedTtlMs = 5000;
        constexpr std::size_t kMaxAliases = 64;
        const auto now = GetTickCount64();
        for (auto& alias : aliases) {
            if (alias.appId != appId) continue;
            const auto ttl = alias.executablePath.empty() ? kUnresolvedTtlMs : kResolvedTtlMs;
            if (!FreshWithin(alias.resolvedAt, now, ttl)) {
                std::wstring resolved;
                if (ResolveAppExecutable(appId, resolved)) {
                    alias.executablePath = std::move(resolved);
                } else {
                    alias.executablePath.clear();
                }
                alias.resolvedAt = now;
            }
            return alias.executablePath;
        }
        if (aliases.size() >= kMaxAliases) aliases.erase(aliases.begin());
        std::wstring resolved;
        if (!ResolveAppExecutable(appId, resolved)) resolved.clear();
        aliases.push_back(AliasEntry{std::wstring(appId), std::move(resolved), now});
        return aliases.back().executablePath;
    }

    bool Current(ULONGLONG scanGeneration, ULONGLONG started) const noexcept {
        return !stopping.load() && generation.load() == scanGeneration &&
               Fresh(started, GetTickCount64());
    }

    void Publish(std::vector<Hit> next, std::vector<RECT> nextTaskbars,
                 ULONGLONG scanGeneration) noexcept {
        AcquireSRWLockExclusive(&lock);
        if (!stopping.load() && generation.load() == scanGeneration) {
            buttons.swap(next);
            taskbars.swap(nextTaskbars);
            publishedGeneration = scanGeneration;
        }
        ReleaseSRWLockExclusive(&lock);
        // Release old snapshots outside the lock.
    }

    // Each button arrives with its properties already cached, so reading the
    // array makes no further calls into Explorer.
    bool Read(IUIAutomationElementArray* buttons, const TaskbarRoot& root,
              ULONGLONG started, std::vector<Hit>& hits) {
        int count = 0;
        if (FAILED(buttons->get_Length(&count)) || count < 0 ||
            hits.size() + static_cast<std::size_t>(count) > kMaxButtons) return false;
        for (int i = 0; i < count; ++i) {
            ComPtr<IUIAutomationElement> node;
            if (FAILED(buttons->GetElement(i, &node)) || !node) return false;
            BOOL offscreen = TRUE, enabled = FALSE;
            RECT rect{}, clipped{};
            Bstr id;
            Bstr name;
            if (FAILED(node->get_CachedIsOffscreen(&offscreen)) ||
                FAILED(node->get_CachedIsEnabled(&enabled)) ||
                FAILED(node->get_CachedBoundingRectangle(&rect)) ||
                FAILED(node->get_CachedAutomationId(&id.value)) ||
                FAILED(node->get_CachedName(&name.value))) return false;
            if (offscreen || !enabled || !IntersectRect(&clipped, &rect, &root.rect)) continue;
            const std::wstring_view value(id.value ? id.value : L"", SysStringLen(id.value));
            if (!CleanText(value)) return false;
            auto hit = std::make_shared<ButtonHit>();
            hit->taskbar = root.hwnd;
            hit->taskbarProcessId = root.pid;
            hit->taskbarProcessCreationTime = root.created;
            hit->observedAtMs = started; // never extend freshness after a slow call
            hit->physicalRect = clipped;
            hit->automationId.assign(value);
            if (value.substr(0, kAppIdPrefix.size()) == kAppIdPrefix) {
                const auto appId = value.substr(kAppIdPrefix.size());
                if (!appId.empty()) hit->executablePath = ExecutableForApp(appId);
            }
            if (name.value) {
                const std::wstring_view label(name.value, SysStringLen(name.value));
                if (!label.empty() && !CleanText(label)) return false;
                hit->name.assign(label);
            }
            hits.push_back(std::move(hit));
        }
        return true;
    }

    bool Scan(IUIAutomation2* automation, IUIAutomationCondition* buttonCondition,
              IUIAutomationCacheRequest* request, ULONGLONG scanGeneration,
              std::vector<Hit>& hits, std::vector<RECT>& taskbarRects) {
        const auto started = GetTickCount64();
        struct Roots {
            HWND values[8]{};
            unsigned count = 0;
            unsigned visited = 0;
            bool complete = true;
        } roots;
        const BOOL enumerated = EnumWindows([](HWND hwnd, LPARAM context) -> BOOL {
            auto& list = *reinterpret_cast<Roots*>(context);
            if (++list.visited > 4096) { list.complete = false; return FALSE; }
            if (!TaskbarClass(hwnd) || !IsWindowVisible(hwnd)) return TRUE;
            if (list.count == 8) { list.complete = false; return FALSE; }
            list.values[list.count++] = hwnd;
            return TRUE;
        }, reinterpret_cast<LPARAM>(&roots));
        if (!enumerated || !roots.complete) return false;
        TaskbarRoot before[8]{};
        for (unsigned i = 0; i < roots.count; ++i) {
            if (!Current(scanGeneration, started) || !ReadRoot(roots.values[i], before[i])) return false;
            taskbarRects.push_back(before[i].rect);
            // One FindAll per taskbar. Walking the tree child by child made a
            // cross-process call per node, and with the pointer parked near
            // the taskbar Explorer spent 10.6 s of CPU a minute answering them.
            ComPtr<IUIAutomationElement> root;
            ComPtr<IUIAutomationElementArray> buttons;
            if (!Current(scanGeneration, started) ||
                FAILED(automation->ElementFromHandle(roots.values[i], &root)) || !root ||
                FAILED(root->FindAllBuildCache(TreeScope_Descendants, buttonCondition,
                                               request, &buttons)) ||
                !Current(scanGeneration, started)) return false;
            if (buttons && !Read(buttons.Get(), before[i], started, hits)) return false;
        }
        for (unsigned i = 0; i < roots.count; ++i) {
            TaskbarRoot after;
            if (!Current(scanGeneration, started) || !ReadRoot(roots.values[i], after) ||
                !SameRoot(before[i], after)) return false;
        }
        return Current(scanGeneration, started);
    }

    void Collect() {
        const HRESULT initialized = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        if (FAILED(initialized)) return;
        struct Apartment { ~Apartment() { CoUninitialize(); } } apartment;
        const auto previousDpi = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        if (!previousDpi) return;
        struct DpiRestore {
            DPI_AWARENESS_CONTEXT value;
            ~DpiRestore() { SetThreadDpiAwarenessContext(value); }
        } dpi{previousDpi};
        ComPtr<IUIAutomation2> automation;
        if (FAILED(CoCreateInstance(__uuidof(CUIAutomation8), nullptr, CLSCTX_INPROC_SERVER,
                                    IID_PPV_ARGS(&automation))) ||
            FAILED(automation->put_ConnectionTimeout(200)) ||
            FAILED(automation->put_TransactionTimeout(200))) return;
        // Search the raw view, which holds every element; a cache request
        // otherwise limits FindAll to the control view.
        ComPtr<IUIAutomationCondition> rawView;
        ComPtr<IUIAutomationCondition> buttonCondition;
        ComPtr<IUIAutomationCacheRequest> request;
        Bstr buttonClass{SysAllocString(L"Taskbar.TaskListButtonAutomationPeer")};
        VARIANT className{};
        className.vt = VT_BSTR;
        className.bstrVal = buttonClass.value;
        if (!buttonClass.value || FAILED(automation->get_RawViewCondition(&rawView)) ||
            FAILED(automation->CreatePropertyCondition(UIA_ClassNamePropertyId, className,
                                                       &buttonCondition)) ||
            FAILED(automation->CreateCacheRequest(&request)) ||
            FAILED(request->put_TreeScope(TreeScope_Element)) ||
            FAILED(request->put_TreeFilter(rawView.Get()))) return;
        for (PROPERTYID property : {UIA_AutomationIdPropertyId,
                UIA_NamePropertyId, UIA_BoundingRectanglePropertyId,
                UIA_IsOffscreenPropertyId, UIA_IsEnabledPropertyId}) {
            if (FAILED(request->AddProperty(property))) return;
        }
        while (!stopping.load()) {
            if (!demanded.load()) {
                // Nothing stowed, or the pointer is away from every taskbar:
                // no click can need a hit. Published hits age out by TTL.
                if (WaitForSingleObject(wake.value, INFINITE) == WAIT_FAILED) break;
                continue;
            }
            const auto scanGeneration = generation.load();
            std::vector<Hit> next;
            std::vector<RECT> nextTaskbars;
            if (!Scan(automation.Get(), buttonCondition.Get(), request.Get(), scanGeneration, next,
                      nextTaskbars)) {
                next.clear(); // no partially enumerated snapshot
                nextTaskbars.clear();
            }
            Publish(std::move(next), std::move(nextTaskbars), scanGeneration);
            if (stopping.load()) break;
            if (WaitForSingleObject(wake.value, kPollMs) == WAIT_FAILED) break;
        }
    }

    static unsigned __stdcall Run(void* argument) noexcept {
        std::unique_ptr<std::shared_ptr<State>> owner(
            static_cast<std::shared_ptr<State>*>(argument));
        auto state = std::move(*owner);
        owner.reset();
        try { state->Collect(); } catch (...) { /* Fail closed, including allocation failure. */ }
        state->stopping.store(true);
        state->generation.fetch_add(1);
        workerActive.store(false); // COM/apartment cleanup has finished
        return 0;
    }
};

Cache::Cache() : state_(std::make_shared<State>()) {}
Cache::~Cache() { Stop(); }

bool Cache::Start() {
    if (!state_->wake.value || state_->thread.value) return false;
    bool expected = false;
    if (!workerActive.compare_exchange_strong(expected, true)) return false;
    auto* owner = new (std::nothrow) std::shared_ptr<State>(state_);
    if (!owner) { workerActive.store(false); return false; }
    state_->stopping.store(false);
    state_->thread.value = reinterpret_cast<HANDLE>(
        _beginthreadex(nullptr, 0, &State::Run, owner, 0, nullptr));
    if (!state_->thread.value) {
        delete owner;
        state_->stopping.store(true);
        workerActive.store(false);
        return false;
    }
    return true;
}

Hit Cache::TryHit(POINT physicalScreenPoint) const noexcept {
    auto& state = *state_;
    if (state.stopping.load() || !TryAcquireSRWLockShared(&state.lock)) return {};
    Hit found;
    const auto generation = state.generation.load();
    const auto now = GetTickCount64();
    if (state.publishedGeneration == generation) {
        for (const auto& hit : state.buttons) {
            if (!Fresh(hit->observedAtMs, now) || !PtInRect(&hit->physicalRect, physicalScreenPoint))
                continue;
            if (found) { found.reset(); break; } // overlapping rectangles cannot select a target
            found = hit;
        }
    }
    if (state.stopping.load() || state.generation.load() != generation) found.reset();
    ReleaseSRWLockShared(&state.lock);
    return found;
}

bool Cache::InTaskbarBounds(POINT physicalScreenPoint) const noexcept {
    auto& state = *state_;
    if (state.stopping.load() || !TryAcquireSRWLockShared(&state.lock)) return false;
    bool inside = false;
    const auto generation = state.generation.load();
    if (state.publishedGeneration == generation) {
        for (const auto& rect : state.taskbars) {
            if (PtInRect(&rect, physicalScreenPoint)) {
                inside = true;
                break;
            }
        }
    }
    if (state.stopping.load() || state.generation.load() != generation) inside = false;
    ReleaseSRWLockShared(&state.lock);
    return inside;
}

void Cache::SetDemand(bool demanded) noexcept {
    // Wake only. Published hits already age out by TTL, and older taskbar
    // bounds only enable a census and diagnostics. Invalidating here dropped
    // both bounds and AppsFolder aliases, so a click that beat the first scan
    // left no diagnostic and every approach redid shell lookups.
    if (state_->demanded.exchange(demanded) != demanded && demanded && state_->wake.value)
        SetEvent(state_->wake.value);
}

void Cache::Invalidate() noexcept {
    state_->generation.fetch_add(1);
    if (state_->wake.value) SetEvent(state_->wake.value);
}

StopResult Cache::Stop(DWORD waitMs) noexcept {
    state_->stopping.store(true);
    Invalidate();
    if (!state_->thread.value) return StopResult::Stopped;
    const DWORD boundedWait = waitMs > 1000 ? 1000 : waitMs;
    return WaitForSingleObject(state_->thread.value, boundedWait) == WAIT_OBJECT_0 ?
        StopResult::Stopped : StopResult::WorkerStillExiting;
}

} // namespace ledge::native::taskbar

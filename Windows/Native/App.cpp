#include "App.h"

#include "DestroyGenerations.h"
#include "EdgeIndicator.h"
#include "Log.h"
#include "SettingsProtocol.h"
#include "TickPolicy.h"
#include "TrayFlyout.h"
#include "Update.h"

#include <dwmapi.h>
#include <mmsystem.h>
#include <objbase.h>
#include <shellapi.h>
#include <shellscalingapi.h>
#include <wtsapi32.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <filesystem>
#include <optional>
#include <string>
#include <utility>

namespace ledge::native {
namespace {
constexpr UINT kRevealHotkeyId = 1;
constexpr UINT kStowHotkeyId = 2;
constexpr UINT kTrayMessage = WM_APP + 10;
constexpr UINT kExitCommand = 40001;
constexpr UINT kCheckUpdatesCommand = 40002;
constexpr UINT kRestoreAllCommand = 40003;
constexpr UINT kSettingsCommand = 40004;
constexpr UINT kToggleCurrentCommand = 40005;
constexpr UINT kFirstWindowToggleCommand = 40100;
constexpr UINT kFirstWindowPinCommand = 40200;
constexpr UINT kFirstWindowRestoreCommand = 40300;
constexpr UINT kFirstWindowTakeoverCommand = 41000;
constexpr UINT kTrayCallbackRightButtonUp = WM_RBUTTONUP;
constexpr UINT_PTR kWindowTimerId = 1;
constexpr UINT_PTR kTrayReaddTimerId = 2;
// Same window as the macOS StatusPopoverController.closedJustNow guard: the
// mouse-down on the tray icon deactivates (closes) the flyout, and the
// mouse-up that follows must not open it again.
constexpr ULONGLONG kTrayFlyoutReopenGuardMs = 300;
constexpr UINT_PTR kGeometrySettleTimerId = 4;
constexpr UINT_PTR kTaskbarClickRetryTimerId = 5;
constexpr UINT kTaskbarReplayMessage = WM_APP + 103;
constexpr UINT kTaskbarClickRetryIntervalMs = 16;
// A swallowed click is only applied after Explorer's post-input layout has
// been observed again, which means waiting for the UIA worker's next
// publication plus that scan's own duration. A 16x16 ms budget is
// shorter than one worker period, so a click that arrived just after a
// publication was always handed back to Explorer instead of being applied.
// The budget stays inside kTaskbarClickAgeMs so an expired gesture still fails
// open rather than being held indefinitely.
constexpr unsigned kTaskbarClickMaxRetries = 44;
// Reconcile only after the same quiet period used by the controllers. A
// shorter timer can still read a half-rebuilt monitor topology and then
// rehome a window before the settling guard expires.
constexpr UINT kGeometrySettleDelayMs = 20000;
constexpr ULONGLONG kGeometrySettlingWindowMs = 20000;
// Explorer can remain unavailable for longer than the fast-start window,
// especially after a shell restart or inside a remote session. Keep the
// first retries tight, then stay alive with a cheap 5-second retry until the
// icon is accepted or the app exits.
constexpr UINT kTrayReaddDelaysMs[] = {100, 250, 500, 1000, 1500, 5000};
// SetTimer is not vblank-synchronised, but the native HWND path must write
// more densely than one display frame. QPC below supplies the real progress;
// this interval supplies enough samples for a 220 ms transition.
// WindowTickInterval selects 8 ms only while an animation or drag is active.
constexpr UINT kDestroyMessage = WM_APP + 96;
constexpr UINT kForegroundChangedMessage = WM_APP + 97;
constexpr UINT kMoveSizeEndedMessage = WM_APP + 98;
constexpr UINT kExitMessage = WM_APP + 99;
constexpr UINT kMoveSizeStartedMessage = WM_APP + 100;
constexpr UINT kMoveSizeBoundaryMessage = WM_APP + 101;
constexpr UINT kTaskbarClickMessage = WM_APP + 102;
// Taskbar diagnostics are recorded by the input hook and formatted here.
constexpr UINT kTaskbarDiagnosticMessage = WM_APP + 104;
constexpr UINT kApplicationActivityRefreshMessage = WM_APP + 106;
constexpr ULONGLONG kTaskbarSnapshotAgeMs = 250;
// How far inside a work area the pointer must be before the taskbar band stops
// counting. Small enough that the band is still the taskbar, large enough that
// a pointer heading for the taskbar arms the census before the click lands.
constexpr LONG kTaskbarBandMargin = 8;
// Distance from the work-area edge at which the taskbar UIA worker wakes.
constexpr LONG kTaskbarScanApproachMargin = 200;
// The UIA worker republishes button rectangles every 400 ms, so a freshness
// window that short is a coin flip: a click that lands just before the next
// publication would be dropped even though the button it hit is unchanged.
constexpr ULONGLONG kTaskbarButtonAgeMs = 750;
// The window census walks every top-level window's process, window properties
// and package identity, so it can take far longer than a UIA button scan. Its
// result stays usable for this long: every acting path re-validates the exact
// HWND, session token, process and taskbar identity before it moves a window.
constexpr ULONGLONG kTaskbarCensusAgeMs = 2000;
constexpr ULONGLONG kTaskbarCensusLogIntervalMs = 1000;
constexpr ULONGLONG kTaskbarClickAgeMs = 750;

// The census reads only windows that can own a taskbar button. A minimized
// taskbar window can be reported as not visible by some window managers/remote
// sessions while its task button remains selectable, so iconic windows count.
// APPWINDOW can force an owned/tool window onto the taskbar. Without it, a
// NOACTIVATE window never gets a button; File Explorer's hover preview is one,
// and it shares explorer.exe with File Explorer windows, so counting it made
// every click after a one-second hover ambiguous.
bool CanOwnTaskbarButton(HWND window) noexcept {
    const auto style = GetWindowLongPtrW(window, GWL_EXSTYLE);
    return (style & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) == 0 ||
           (style & WS_EX_APPWINDOW) != 0;
}

bool TaskbarCensusCanSee(HWND window) noexcept {
    return (IsWindowVisible(window) || IsIconic(window)) && CanOwnTaskbarButton(window);
}

UpdateCheckFrequency ToUpdateCheckFrequency(const std::wstring& value) noexcept {
    if (value == L"never") return UpdateCheckFrequency::never;
    if (value == L"everyLaunch") return UpdateCheckFrequency::everyLaunch;
    return UpdateCheckFrequency::weekly;
}

std::filesystem::path CurrentModulePath() {
    std::wstring path(32768, L'\0');
    const DWORD length = GetModuleFileNameW(nullptr, path.data(),
                                             static_cast<DWORD>(path.size()));
    if (length == 0 || length >= path.size()) return {};
    path.resize(length);
    return std::filesystem::path(std::move(path));
}

std::wstring FullPathForMaintenance(const std::wstring& value) {
    if (value.empty()) return {};
    std::wstring buffer(1024, L'\0');
    for (;;) {
        const DWORD length = GetFullPathNameW(value.c_str(), static_cast<DWORD>(buffer.size()),
                                              buffer.data(), nullptr);
        if (length == 0) return {};
        if (length < buffer.size()) {
            buffer.resize(length);
            return buffer;
        }
        buffer.resize(static_cast<std::size_t>(length) + 1);
    }
}

bool IsMaintenanceBinaryAtRoot(const std::wstring& file, const std::wstring& directory) {
    const auto actual = FullPathForMaintenance(file);
    if (actual.empty()) return false;
    for (const wchar_t* name : {L"Ledge.exe", L"LedgeNative.exe"}) {
        const auto expected = FullPathForMaintenance(
            (std::filesystem::path(directory) / name).wstring());
        if (!expected.empty() &&
            CompareStringOrdinal(actual.c_str(), -1, expected.c_str(), -1,
                                 TRUE) == CSTR_EQUAL) {
            return true;
        }
    }
    return false;
}

// Pure adapter seams: use subtraction only after checking clock ordering.
constexpr bool IsFreshTaskbarSample(ULONGLONG now, ULONGLONG at,
                                    ULONGLONG lifetime) noexcept {
    return at != 0 && now >= at && now - at <= lifetime;
}
static_assert(IsFreshTaskbarSample(350, 100, 250));
static_assert(!IsFreshTaskbarSample(351, 100, 250));
static_assert(!IsFreshTaskbarSample(99, 100, 250));
static_assert(!IsFreshTaskbarSample(100, 0, 250));

bool SameTaskbarIdentity(const taskbar::WindowIdentity& lhs,
                         const taskbar::WindowIdentity& rhs) noexcept {
    return lhs.processId != 0 && lhs.processCreationTime != 0 &&
        lhs.processId == rhs.processId &&
        lhs.processCreationTime == rhs.processCreationTime &&
        lhs.windowAppId == rhs.windowAppId && lhs.processAppId == rhs.processAppId &&
        lhs.executablePath == rhs.executablePath;
}

bool SameTaskbarButton(const taskbar::ButtonHit& lhs,
                       const taskbar::ButtonHit& rhs) noexcept {
    return lhs.taskbar == rhs.taskbar &&
        lhs.taskbarProcessId == rhs.taskbarProcessId &&
        lhs.taskbarProcessCreationTime == rhs.taskbarProcessCreationTime &&
        lhs.automationId == rhs.automationId &&
        lhs.name == rhs.name;
}
constexpr ULONGLONG kMoveSizeWatchdogMs = 5000;
constexpr ULONGLONG kMoveSizeHardWatchdogMs = 30000;
constexpr LPARAM kMoveBoundaryMinimize = 1;
constexpr LPARAM kMoveBoundaryDesktopSwitch = 2;
constexpr wchar_t kInstanceMutexName[] = L"Local\\Ledge.Native.Instance";
App* g_app = nullptr;
constexpr wchar_t kMessageClass[] = L"LedgeNativeMessageWindow";
constexpr wchar_t kSettingsWindowPropertyName[] = L"Ledge.Settings.MainWindow.v1";
constexpr ULONG_PTR kSettingsWindowPropertyMarker = 1;

using WtsRegisterSessionNotification = BOOL(WINAPI*)(HWND, DWORD);
using WtsUnregisterSessionNotification = BOOL(WINAPI*)(HWND);

struct WindowProcessIdentity {
    DWORD processId = 0;
    ULONGLONG processCreationTime = 0;
    std::wstring imagePath;
};

std::optional<WindowProcessIdentity> CaptureWindowProcessIdentity(HWND window) {
    DWORD processId = 0;
    if (GetWindowThreadProcessId(window, &processId) == 0 || processId == 0) {
        return std::nullopt;
    }

    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (!process) return std::nullopt;

    FILETIME creation{}, exit{}, kernel{}, user{};
    const BOOL timed = GetProcessTimes(process, &creation, &exit, &kernel, &user);
    std::wstring path(1024, L'\0');
    DWORD length = static_cast<DWORD>(path.size());
    while (timed && !QueryFullProcessImageNameW(process, 0, path.data(), &length)) {
        if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || path.size() >= 32768) {
            CloseHandle(process);
            return std::nullopt;
        }
        path.resize(path.size() * 2);
        length = static_cast<DWORD>(path.size());
    }
    CloseHandle(process);
    if (!timed || length == 0 || length >= path.size()) return std::nullopt;
    path.resize(length);
    return WindowProcessIdentity{
        .processId = processId,
        .processCreationTime = (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) |
                               static_cast<ULONGLONG>(creation.dwLowDateTime),
        .imagePath = std::move(path),
    };
}

std::optional<DWORD> IntegrityLevel(HANDLE process) noexcept {
    HANDLE token = nullptr;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token)) return std::nullopt;
    alignas(TOKEN_MANDATORY_LABEL) BYTE buffer[sizeof(TOKEN_MANDATORY_LABEL) + SECURITY_MAX_SID_SIZE]{};
    DWORD length = 0;
    const BOOL read = GetTokenInformation(token, TokenIntegrityLevel, buffer, sizeof(buffer), &length);
    CloseHandle(token);
    if (!read) return std::nullopt;
    const PSID sid = reinterpret_cast<TOKEN_MANDATORY_LABEL*>(buffer)->Label.Sid;
    const UCHAR count = *GetSidSubAuthorityCount(sid);
    if (count == 0) return std::nullopt;
    return *GetSidSubAuthority(sid, count - 1);
}

// UIPI stops a lower-integrity process from moving or tagging the window, so a
// stow request for it can only fail. Unknown levels count as not higher.
bool RunsAboveOurIntegrity(HWND window) noexcept {
    DWORD processId = 0;
    if (GetWindowThreadProcessId(window, &processId) == 0 || processId == 0) return false;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (!process) return false;
    const auto theirs = IntegrityLevel(process);
    CloseHandle(process);
    const auto ours = IntegrityLevel(GetCurrentProcess());
    return theirs && ours && *theirs > *ours;
}

std::filesystem::path DefaultRescuePath() {
    std::filesystem::path base = std::filesystem::path(L".");
    std::wstring value(32768, L'\0');
    const DWORD length = GetEnvironmentVariableW(L"LOCALAPPDATA", value.data(),
                                                 static_cast<DWORD>(value.size()));
    if (length != 0 && length < value.size()) {
        value.resize(length);
        base = std::filesystem::path(std::move(value));
    }
    return base / L"Ledge" / L"rescue.v1.json";
}

bool HotkeysConflict(const AppConfig& config) noexcept {
    return config.revealHotkeyEnabled && config.stowHotkeyEnabled &&
           config.revealHotkeyModifiers == config.stowHotkeyModifiers &&
           config.revealHotkeyVirtualKey == config.stowHotkeyVirtualKey;
}

// True when the candidate asks for at least one global hotkey. The pair is
// only retried when the user still wants it, so "both disabled" never reports
// a registration problem.
bool HotkeysRequested(const AppConfig& config) noexcept {
    return config.revealHotkeyEnabled || config.stowHotkeyEnabled;
}

// RegisterHotKey is a system-wide resource: any other process can own the
// combination. Re-registering an unchanged pair on every settings write turned
// that foreign conflict into a blanket "settings could not be saved" failure,
// so the pair is only touched when the user changed it.
bool SameHotkeyConfiguration(const AppConfig& lhs, const AppConfig& rhs) noexcept {
    return lhs.revealHotkeyEnabled == rhs.revealHotkeyEnabled &&
           lhs.revealHotkeyModifiers == rhs.revealHotkeyModifiers &&
           lhs.revealHotkeyVirtualKey == rhs.revealHotkeyVirtualKey &&
           lhs.stowHotkeyEnabled == rhs.stowHotkeyEnabled &&
           lhs.stowHotkeyModifiers == rhs.stowHotkeyModifiers &&
           lhs.stowHotkeyVirtualKey == rhs.stowHotkeyVirtualKey;
}

std::wstring MenuWindowTitle(std::wstring title) {
    constexpr std::size_t kMaxTitleLength = 64;
    for (wchar_t& character : title) {
        if (character == L'\r' || character == L'\n' || character == L'\t' ||
            character < L' ') {
            character = L' ';
        }
    }
    if (title.size() > kMaxTitleLength) {
        title.resize(kMaxTitleLength - 3);
        title += L"...";
    }

    // MF_STRING treats '&' as an accelerator marker. Window titles are user
    // content, so escape it before putting the title in a native menu.
    std::wstring escaped;
    escaped.reserve(title.size());
    for (const wchar_t character : title) {
        if (character == L'&') escaped += L"&&";
        else escaped += character;
    }
    return escaped;
}

// Records one monitor's rectangle, work area, primary flag and effective DPI.
// A failed read sets `failed` and keeps enumerating: EnumDisplayMonitors' own
// return value is not a reliable failure signal, so the caller rejects the whole
// capture explicitly rather than trusting a partial list.
BOOL CALLBACK CollectMonitorBoxes(HMONITOR monitor, HDC, LPRECT, LPARAM context) {
    auto& capture = *reinterpret_cast<TopologyCapture*>(context);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) {
        capture.failed = true;
        return TRUE;
    }
    // GetDpiForMonitor(MDT_EFFECTIVE_DPI) returns the actual per-display DPI for
    // this per-monitor-aware (V2) process. A failed or zero read is a hard
    // failure so a partial layout is never mistaken for a real change.
    UINT dpiX = 0;
    UINT dpiY = 0;
    if (FAILED(GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &dpiX, &dpiY)) || dpiX == 0) {
        capture.failed = true;
        return TRUE;
    }
    MonitorBox box;
    box.left = info.rcMonitor.left;
    box.top = info.rcMonitor.top;
    box.right = info.rcMonitor.right;
    box.bottom = info.rcMonitor.bottom;
    box.workLeft = info.rcWork.left;
    box.workTop = info.rcWork.top;
    box.workRight = info.rcWork.right;
    box.workBottom = info.rcWork.bottom;
    box.primary = (info.dwFlags & MONITORINFOF_PRIMARY) != 0;
    box.dpi = dpiX;
    capture.monitors.push_back(box);
    return TRUE;
}
}

App::App() : configPath_(AppConfig::DefaultPath()), windows_(DefaultRescuePath(), config_) {}


void App::EmitEmbeddedEvent(unsigned eventCode, const char* messageUtf8) noexcept {
    try {
        if (embeddedCallbacks_.onEvent) {
            embeddedCallbacks_.onEvent(embeddedCallbacks_.userData, eventCode,
                                       messageUtf8 ? messageUtf8 : "");
        }
    } catch (...) {
        // The C ABI must never let a host callback exception unwind through
        // native code or the DLL boundary.
        Log(L"Embedded host callback threw; exception was contained");
    }
}

int App::RunEmbedded(const std::filesystem::path& configPath, EmbeddedCallbacks callbacks,
                     HINSTANCE moduleInstance) {
    embeddedMode_ = true;
    embeddedCallbacks_ = callbacks;
    embeddedReady_.store(false, std::memory_order_release);
    embeddedSettingsOpen_.store(false, std::memory_order_release);
    // Do not reset embeddedStopPending_ here: the host may request stop after
    // runActive is published but before this native thread reaches Initialize.
    // The durable atomic intent is consumed by the ready-thread handoff below.
    embeddedStopRequested_ = false;
    embeddedCloseRequestSent_ = false;
    embeddedSettingsLaunchPending_ = false;
    embeddedSettingsWindow_ = nullptr;
    embeddedSettingsProcessId_ = 0;
    duplicateInstance_ = false;
    duplicateRequestDelivered_ = false;
    configPath_ = configPath;

    // The DLL is hosted by Ledge.exe, so parse the host's exact argv tokens
    // here rather than assuming every embedded run is a background start. A
    // flag-free resident remains a background start for duplicate handling.
    const auto startupCommand = maintenance::ParseCommandLine(GetCommandLineW());
    settingsRequested_ = startupCommand.valid && startupCommand.settings;
    backgroundRequested_ = startupCommand.valid &&
        (startupCommand.background || !startupCommand.settings);

    bool initialized = false;
    int messageResult = 0;
    try {
        initialized = Initialize(moduleInstance);
        if (!initialized && duplicateRequestDelivered_) {
            // A duplicate --settings process successfully delivered its request
            // to the resident. This is a normal short-lived forwarding exit,
            // not an embedded-runtime initialization failure.
            initialized = true;
            messageResult = 0;
        } else if (!initialized) {
            EmitEmbeddedEvent(5, "native runtime initialization failed");
        } else {
            // The message HWND is not readiness. Publish it only after every
            // Initialize gate has completed successfully.
            embeddedReady_.store(true, std::memory_order_release);
            Update::Init(messageWindow_, true, ToUpdateCheckFrequency(config_.updateCheckFrequency));
            RefreshUpdateShutdownGate();
            if (embeddedStopPending_.load(std::memory_order_acquire) &&
                PostMessageW(messageWindow_, embeddedStopMessage_, 0, 0) == FALSE) {
                Log(L"Could not deliver durable pre-ready stop request: %lu",
                    GetLastError());
            }
            MSG message{};
            while ((messageResult = GetMessageW(&message, nullptr, 0, 0)) > 0) {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
            if (messageResult < 0) {
                Log(L"GetMessageW failed in embedded runtime: %lu", GetLastError());
            }

            // A stray WM_QUIT must not tear down native hooks or the message
            // window while WinUI Settings is still registered. Ask the host
            // to flush/close and keep this thread alive until its exact
            // unregister arrives. A pending request without an HWND can be
            // cancelled safely as part of the already-requested process exit.
            while (IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_) {
                if (!IsEmbeddedSettingsOpen()) {
                    embeddedSettingsLaunchPending_ = false;
                    RefreshUpdateShutdownGate();
                    break;
                }
                embeddedStopRequested_ = true;
                RequestEmbeddedSettingsClose();
                MSG deferred{};
                const int deferredResult = GetMessageW(&deferred, nullptr, 0, 0);
                if (deferredResult > 0) {
                    TranslateMessage(&deferred);
                    DispatchMessageW(&deferred);
                } else if (deferredResult < 0) {
                    Log(L"GetMessageW failed while waiting for embedded Settings close: %lu",
                        GetLastError());
                    Sleep(50);
                }
                // WM_QUIT is deliberately consumed while Settings is open;
                // ClearEmbeddedSettingsWindow posts a fresh quit after the
                // managed flush has completed.
            }
        }
    } catch (...) {
        EmitEmbeddedEvent(5, "native runtime exception was contained");
    }

    embeddedReady_.store(false, std::memory_order_release);

    bool shutdownOk = false;
    try {
        // Shutdown is also required after a partially completed Initialize;
        // it releases any mutex/window/hook/config state acquired before the
        // failing gate.
        shutdownOk = Shutdown();
    } catch (...) {
        Log(L"Unhandled exception during embedded native shutdown");
    }
    embeddedMode_ = false;
    if (!initialized || messageResult < 0 || !shutdownOk) return EXIT_FAILURE;
    return static_cast<int>(messageResult == 0 ? EXIT_SUCCESS : messageResult);
}

bool App::RequestEmbeddedStop() noexcept {
    embeddedStopPending_.store(true, std::memory_order_release);
    if (!embeddedReady_.load(std::memory_order_acquire)) {
        // Initialize will publish readiness and enqueue this durable intent.
        return true;
    }
    const HWND messageWindow = messageWindow_;
    if (!messageWindow ||
        PostMessageW(messageWindow, embeddedStopMessage_, 0, 0) == FALSE) {
        embeddedStopPending_.store(false, std::memory_order_release);
        return false;
    }
    return true;
}

bool App::RequestEmbeddedSettings() noexcept {
    if (!embeddedReady_.load(std::memory_order_acquire) ||
        embeddedStopPending_.load(std::memory_order_acquire) || !messageWindow_) return false;
    return PostMessageW(messageWindow_, embeddedSettingsMessage_, 0, 0) != FALSE;
}

HWND App::EmbeddedMessageWindow() const noexcept {
    return embeddedReady_.load(std::memory_order_acquire) ? messageWindow_ : nullptr;
}

bool App::IsEmbeddedSettingsOpen() const noexcept {
    return embeddedSettingsOpen_.load(std::memory_order_acquire);
}

bool App::RegisterEmbeddedSettingsWindow(HWND hwnd, DWORD processId) noexcept {
    if (!embeddedReady_.load(std::memory_order_acquire) ||
        embeddedStopPending_.load(std::memory_order_acquire) || !messageWindow_ ||
        !hwnd || processId == 0 || processId != GetCurrentProcessId()) return false;
    DWORD_PTR result = 0;
    const LRESULT delivered = SendMessageTimeoutW(
        messageWindow_, embeddedRegisterSettingsMessage_, reinterpret_cast<WPARAM>(hwnd),
        static_cast<LPARAM>(processId), SMTO_ABORTIFHUNG | SMTO_BLOCK, 2000, &result);
    return delivered != 0 && result != 0;
}

bool App::UnregisterEmbeddedSettingsWindow(HWND hwnd, DWORD processId) noexcept {
    if (!embeddedReady_.load(std::memory_order_acquire) || !messageWindow_ ||
        !hwnd || processId == 0 || processId != GetCurrentProcessId()) return false;
    DWORD_PTR result = 0;
    const LRESULT delivered = SendMessageTimeoutW(
        messageWindow_, embeddedUnregisterSettingsMessage_, reinterpret_cast<WPARAM>(hwnd),
        static_cast<LPARAM>(processId), SMTO_ABORTIFHUNG | SMTO_BLOCK, 2000, &result);
    return delivered != 0 && result != 0;
}

bool App::IsRegisteredSettingsSender(HWND window) const noexcept {
    if (!window || window != embeddedSettingsWindow_ || embeddedSettingsProcessId_ == 0 ||
        !IsWindow(window)) return false;
    DWORD processId = 0;
    return GetWindowThreadProcessId(window, &processId) != 0 &&
           processId == embeddedSettingsProcessId_;
}

void App::RequestEmbeddedSettingsClose() noexcept {
    if (!embeddedSettingsWindow_ || !IsRegisteredSettingsSender(embeddedSettingsWindow_) ||
        embeddedCloseRequestSent_) return;
    embeddedCloseRequestSent_ = true;
    EmitEmbeddedEvent(6, "settings close requested");
}

void App::ClearEmbeddedSettingsWindow(const char* reason) noexcept {
    if (!embeddedSettingsWindow_ && embeddedSettingsProcessId_ == 0) return;
    embeddedSettingsWindow_ = nullptr;
    embeddedSettingsProcessId_ = 0;
    embeddedSettingsOpen_.store(false, std::memory_order_release);
    embeddedSettingsLaunchPending_ = false;
    embeddedCloseRequestSent_ = false;
    RefreshUpdateShutdownGate();
    EmitEmbeddedEvent(3, reason ? reason : "settings window unregistered");
    if (embeddedStopRequested_) PostQuitMessage(EXIT_SUCCESS);
}

void App::ClearTaskbarIntent() noexcept {
    if (taskbarClickRetryTimerRegistered_) {
        KillTimer(messageWindow_, kTaskbarClickRetryTimerId);
        taskbarClickRetryTimerRegistered_ = false;
    }
    if (++taskbarInputSequence_ == 0) ++taskbarInputSequence_;
    const POINT swallowedDownPoint = taskbarClick_.downPoint;
    taskbarClick_ = {};
    // Cancellation revokes authorization, not the physical DOWN we owe to
    // Explorer. UP must replay from its original location, never from (0, 0).
    if (taskbarSwallowUp_) taskbarClick_.downPoint = swallowedDownPoint;
    taskbarToggleIntent_.Clear();
    // Never clear taskbarSwallowUp_ here: once down was swallowed, its up must
    // also be swallowed even when intervening input cancels the command.
}

void App::InvalidateTaskbarTargets(bool preserveCompletedClick) noexcept {
    // Resetting the published snapshot is one invalidation marker; keep an
    // explicit dirty bit as well because a state-only fingerprint can discover
    // controller mutations that do not pass through this method.
    ++taskbarCensusGeneration_;
    taskbarTargets_.reset();
    taskbarTargetsDirty_ = true;
    // After physical UP, keep the completed gesture until its queued dispatch
    // can revalidate or replay it. Dropping it here loses both swallowed events.
    // Dispatch still requires a fresh census, exact identity, TTL and action.
    if (!preserveCompletedClick || !taskbarClick_.hit || taskbarSwallowUp_) ClearTaskbarIntent();
}

// One line per second at most. A census that cannot measure a managed window
// disables every taskbar click, and the click itself cannot say why.
bool CensusLogAllowed() {
    static ULONGLONG last = 0;
    const auto now = GetTickCount64();
    if (last != 0 && now >= last && now - last < 1000) return false;
    last = now;
    return true;
}

void LogCensusAbort(HRESULT identityResult, bool tokenValid,
                    const taskbar::WindowIdentity& identity, HWND window) {
    if (!CensusLogAllowed()) return;
    Log(L"Taskbar census cannot use managed %p: identity=0x%08lX token=%ls pid=%lu "
        L"created=%llu image=[%ls] title=[%ls]",
        window, static_cast<unsigned long>(identityResult), tokenValid ? L"ok" : L"rejected",
        identity.processId, static_cast<unsigned long long>(identity.processCreationTime),
        identity.executablePath.c_str(), identity.windowTitle.c_str());
}

void LogCensusEmpty() {
    if (!CensusLogAllowed()) return;
    Log(L"Taskbar census found no managed stowed window to measure");
}

// This is deliberately a pure, cheap gate. The 8 ms timer may call it often,
// but a full census is allowed only while the pointer is in a taskbar band and
// only when the cached result is dirty, from a newer generation, absent, or
// aged out. The click path remains independently strict.
bool ShouldRefreshTaskbarTargets(bool pointerInBand, bool dirty,
                                  ULONGLONG generation,
                                  ULONGLONG observedGeneration,
                                  bool hasSnapshot, bool snapshotFresh) noexcept {
    return pointerInBand &&
        (dirty || generation != observedGeneration || !hasSnapshot || !snapshotFresh);
}

void ObserveTaskbarPointerBand(bool pointerInBand, bool& previouslyInBand,
                               bool& dirty) noexcept {
    if (pointerInBand && !previouslyInBand) dirty = true;
    previouslyInBand = pointerInBand;
}

std::vector<taskbar::ManagedTarget> App::CaptureTaskbarTargets(bool& complete) const {
    complete = false;
    std::vector<taskbar::ManagedTarget> result;
    // Include managed windows even when temporarily hidden/minimized. A zero
    // session denotes an unmanaged competitor, never a dispatchable target.
    for (const auto& entry : windows_.StowedEntries()) {
        taskbar::WindowIdentity identity;
        const HRESULT identityResult = taskbar::QueryWindowIdentity(entry.target, identity);
        // The admission identity is only complete with the image path: the
        // coordinator compares all three, and an omitted path is rejected
        // outright, which would silently disable the whole census.
        const bool tokenValid = !FAILED(identityResult) &&
            windows_.ValidateEventToken(entry.target, entry.sessionToken,
                                        identity.processId, identity.processCreationTime,
                                        identity.executablePath);
        if (FAILED(identityResult) || !tokenValid) {
            // Without a complete census no taskbar button is claimable at all,
            // and the click itself cannot say why: record the failing half,
            // throttled, so a broken publisher is visible in the log.
            LogCensusAbort(identityResult, tokenValid, identity, entry.target);
            return {};
        }
        result.push_back({entry.target, entry.sessionToken, true, entry.isExpanded,
                          std::move(identity)});
    }
    if (result.empty()) {
        LogCensusEmpty();
        return {};
    }
    struct Census {
        std::vector<taskbar::ManagedTarget>& targets;
        bool valid = true;
    } census{result};
    const BOOL enumerated = EnumWindows([](HWND window, LPARAM context) -> BOOL {
        auto& state = *reinterpret_cast<Census*>(context);
        // Keep iconic competitors in the census; otherwise a same-AppID
        // unmanaged button can look like the sole managed target and a normal
        // shell click may be swallowed as a Ledge toggle. Ordinary owned
        // windows are included conservatively; extra ambiguity is safe.
        if (!TaskbarCensusCanSee(window)) return TRUE;
        if (std::any_of(state.targets.begin(), state.targets.end(),
                        [window](const auto& target) { return target.hwnd == window; })) return TRUE;
        try {
            taskbar::WindowIdentity identity;
            if (state.targets.size() >= 512) {
                state.valid = false;
                return FALSE;
            }
            // An unrelated protected/system window may refuse identity
            // queries. It cannot be matched to a taskbar button, so skip it
            // instead of invalidating the entire census and eating clicks.
            if (FAILED(taskbar::QueryWindowIdentity(window, identity)) ||
                identity.processId == 0 || identity.processCreationTime == 0) {
                return TRUE;
            }
            state.targets.push_back({window, 0, false, false, std::move(identity)});
        } catch (...) {
            state.valid = false;
            return FALSE;
        }
        return TRUE;
    }, reinterpret_cast<LPARAM>(&census));
    complete = enumerated && census.valid;
    return result;
}

// True while the pointer sits in a taskbar band: on a monitor, but not well
// inside that monitor's work area. Windows draws a taskbar (or an auto-hidden
// one that appears on hover) exactly in the ring between the monitor rectangle
// and the work area, so this needs no knowledge of which shell window currently
// owns it, and it is correct for a taskbar on any edge or on any monitor.
bool App::PointerInTaskbarBand(LONG margin) const {
    POINT cursor{};
    if (!GetCursorPos(&cursor)) return false;
    // A revealed auto-hide taskbar can overlap the work area. The observed
    // shell bounds supplement the edge band; they only enable a census and
    // never authorize interception or a target window.
    if (taskbarCache_.InTaskbarBounds(cursor)) return true;
    const HMONITOR monitor = MonitorFromPoint(cursor, MONITOR_DEFAULTTONULL);
    if (!monitor) return false;
    MONITORINFO info{sizeof(info)};
    if (!GetMonitorInfoW(monitor, &info)) return false;
    // Points within kTaskbarBandMargin of the work area still count: the
    // pointer is on its way to the taskbar, and a click that follows may arrive
    // before the next census would have run.
    RECT interior = info.rcWork;
    InflateRect(&interior, -margin, -margin);
    return PtInRect(&info.rcMonitor, cursor) != FALSE &&
           PtInRect(&interior, cursor) == FALSE;
}

void App::UpdateTaskbarScanDemand() noexcept {
    const auto now = GetTickCount64();
    const bool hasStowed = windows_.HasStowedWindow();
    // Wake the worker while the pointer is still approaching: a UIA walk takes
    // tens of milliseconds, and the census band alone is too thin for the
    // first scan to publish before a quick click lands on a button.
    const bool approaching = hasStowed && PointerInTaskbarBand(kTaskbarScanApproachMargin);
    if (approaching) taskbarScanLingerUntil_ = now + kTaskbarScanLingerMs;
    taskbarCache_.SetDemand(TaskbarScanDemanded(
        hasStowed, approaching, now, taskbarScanLingerUntil_));
}

void App::RefreshTaskbarTargets() {
    const auto now = GetTickCount64();
    const auto stateFingerprint = windows_.TaskbarStateFingerprint();
    if (!taskbarStateFingerprintInitialized_ ||
        stateFingerprint != taskbarObservedStateFingerprint_) {
        taskbarTargetsDirty_ = true;
    }
    const bool pointerInBand = PointerInTaskbarBand(kTaskbarBandMargin);
    ObserveTaskbarPointerBand(pointerInBand, taskbarPointerInBand_, taskbarTargetsDirty_);
    const bool snapshotFresh = taskbarTargets_ &&
        IsFreshTaskbarSample(now, taskbarTargets_->observedAt, kTaskbarCensusAgeMs);
    if (!ShouldRefreshTaskbarTargets(pointerInBand, taskbarTargetsDirty_,
                                     taskbarCensusGeneration_,
                                     taskbarObservedGeneration_,
                                     static_cast<bool>(taskbarTargets_), snapshotFresh)) {
        return;
    }
    // With nothing stowed there is no click Ledge could claim. Mark the
    // current generation observed so the timer stays a no-op until the
    // next explicit stow/reveal/invalidation.
    if (!windows_.HasStowedWindow()) {
        taskbarTargets_.reset();
        taskbarObservedGeneration_ = taskbarCensusGeneration_;
        taskbarObservedStateFingerprint_ = stateFingerprint;
        taskbarStateFingerprintInitialized_ = true;
        taskbarTargetsDirty_ = false;
        return;
    }
    // Never scan away from a taskbar band. This check is kept above the
    // expensive hook/refresh gates so an unavailable hook cannot turn ordinary
    // desktop motion into census work.
    if (!pointerInBand || taskbarRefreshing_ ||
        !mouseInputHook_ || !keyboardInputHook_ || !taskbarCensusHook_) return;
    if (now - taskbarRefreshAt_ < 100) return;
    taskbarRefreshAt_ = now;
    taskbarRefreshing_ = true;
    const auto generation = taskbarCensusGeneration_;
    try {
        bool complete = false;
        auto targets = CaptureTaskbarTargets(complete);
        const auto finished = GetTickCount64();
        const auto elapsed = finished - now;
        ++censusSamples_;
        censusTotalMs_ += elapsed;
        censusMaxMs_ = std::max(censusMaxMs_, elapsed);
        if (censusMetricsLogAt_ == 0 || finished - censusMetricsLogAt_ >= 30000) {
            Log(L"Taskbar census metrics: samples=%llu totalMs=%llu maxMs=%llu targets=%zu complete=%d",
                censusSamples_, censusTotalMs_, censusMaxMs_, targets.size(), complete ? 1 : 0);
            censusMetricsLogAt_ = finished;
            censusSamples_ = censusTotalMs_ = censusMaxMs_ = 0;
        }
        // A complete census replaces the previous one only if no invalidation
        // landed during the walk. Incomplete or superseded work leaves the
        // gate dirty, so the next taskbar-band observation retries safely.
        if (complete && generation == taskbarCensusGeneration_) {
            taskbarTargets_ = std::make_shared<TaskbarTargets>(
                TaskbarTargets{std::move(targets), finished, GetForegroundWindow()});
            taskbarObservedGeneration_ = generation;
            taskbarObservedStateFingerprint_ = stateFingerprint;
            taskbarStateFingerprintInitialized_ = true;
            taskbarTargetsDirty_ = false;
            taskbarCensusLogged_ = false;
        } else if (!taskbarCensusLogged_ ||
                   !IsFreshTaskbarSample(finished, taskbarCensusLogAt_, kTaskbarCensusLogIntervalMs)) {
            taskbarCensusLogged_ = true;
            taskbarCensusLogAt_ = finished;
            Log(L"Taskbar census kept %llu ms of work unused (complete=%d generation=%llu/%llu)",
                finished - now, complete ? 1 : 0,
                static_cast<unsigned long long>(taskbarCensusGeneration_),
                static_cast<unsigned long long>(generation));
        }
    } catch (...) {
        // Resource exhaustion is a missed interception, not a shell input loss.
        // Keep the dirty bit set so a later taskbar-band tick can retry.
    }
    taskbarRefreshing_ = false;
}

LRESULT CALLBACK App::KeyboardInputProc(int code, WPARAM message, LPARAM data) {
    if (code == HC_ACTION && g_app && data) {
        g_app->ClearTaskbarIntent();
        const auto key = reinterpret_cast<const KBDLLHOOKSTRUCT*>(data)->vkCode;
        // Track each side independently; releasing left Ctrl while right Ctrl
        // remains held must not turn a modified shell click into a toggle.
        constexpr DWORD modifiers[] = {VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL,
                                        VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN};
        for (unsigned int index = 0; index < 8; ++index) {
            if (key != modifiers[index]) continue;
            if (message == WM_KEYDOWN || message == WM_SYSKEYDOWN) g_app->taskbarModifiers_ |= 1u << index;
            else if (message == WM_KEYUP || message == WM_SYSKEYUP) g_app->taskbarModifiers_ &= ~(1u << index);
        }
    }
    return CallNextHookEx(nullptr, code, message, data);
}

taskbarhook::ipc::Decision App::CommitTaskbarHookClick(
    const taskbarhook::ipc::ClickData& click, void* context) noexcept {
    auto* self = static_cast<App*>(context);
    if (!self || self->maintenanceMode_ || !click.window || click.processId == 0 ||
        click.processCreated == 0 || !click.claimState ||
        GetTickCount64() < click.tick || GetTickCount64() - click.tick > 750) {
        return taskbarhook::ipc::Decision::passThrough;
    }
    try {
        if (!self->windows_.ToggleTaskbarWindow(click.window, click.processId,
                                                click.processCreated, click.claimState)) {
            return taskbarhook::ipc::Decision::passThrough;
        }
        self->InvalidateTaskbarTargets();
        self->RefreshTrayPresentation();
        return taskbarhook::ipc::Decision::committed;
    } catch (...) {
        return InterlockedCompareExchange(click.claimState, 0, 0) == 1
            ? taskbarhook::ipc::Decision::committed
            : taskbarhook::ipc::Decision::passThrough;
    }
}

bool App::UpdateTimerCadence() noexcept {
    if (!messageWindow_) return false;
    const unsigned interval = windows_.TickIntervalMs();
    if (timerRegistered_ && interval == windowTimerIntervalMs_) return true;
    if (!SetTimer(messageWindow_, kWindowTimerId, interval, nullptr)) {
        Log(L"SetTimer(window controller, %u ms) failed: %lu", interval, GetLastError());
        return false; // The previous timer/resolution remains in force.
    }
    timerRegistered_ = true;
    windowTimerIntervalMs_ = interval;
    if (interval == 8 && !timerResolutionRaised_) {
        timerResolutionRaised_ = timeBeginPeriod(1) == TIMERR_NOERROR;
    } else if (interval != 8 && timerResolutionRaised_) {
        timeEndPeriod(1);
        timerResolutionRaised_ = false;
    }
    return true;
}

void App::RefreshTaskbarHook(bool force) noexcept {
    if (!taskbarHookStarted_) return;
    taskbarHookBridge_.Refresh(force);
}

LRESULT CALLBACK App::MouseInputProc(int code, WPARAM message, LPARAM data) {
    if (code == HC_ACTION && g_app && data && !g_app->maintenanceMode_ &&
        g_app->HandleTaskbarMouse(message, *reinterpret_cast<const MSLLHOOKSTRUCT*>(data))) {
        return 1;
    }
    return CallNextHookEx(nullptr, code, message, data);
}

bool App::HandleTaskbarMouse(WPARAM message, const MSLLHOOKSTRUCT& input) noexcept {
    // Never admit a second owner while the semantic hook is bootstrapping.
    if (taskbarHookBridge_.available() && !taskbarHookBridge_.rejectedBuild()) return false;
    if (input.flags & LLMHF_INJECTED) {
        ClearTaskbarIntent();
        // Injected up cannot discharge the physical down/up suppression pair.
        // Record the press only: synthetic input is never swallowed, but the
        // cached decision shows what a physical click would have claimed.
        if (message == WM_LBUTTONDOWN) RecordTaskbarClick(TaskbarStage::injected, input.pt);
        return false;
    }

    if (message == WM_LBUTTONDOWN && taskbarSwallowUp_) {
        // A hook can miss the physical up when Explorer is restarting, the
        // taskbar is rebuilt, or another input boundary interrupts the gesture.
        // Do not swallow the next real down as a continuation of that stale
        // gesture; fail open and let this down go through normal matching.
        taskbarSwallowUp_ = false;
        ClearTaskbarIntent();
    }
    if (message == WM_LBUTTONUP && taskbarSwallowUp_) {
        taskbarSwallowUp_ = false;
        if (taskbarClick_.hit &&
            PtInRect(&taskbarClick_.hit->physicalRect, input.pt) &&
            IsFreshTaskbarSample(GetTickCount64(), taskbarClick_.at, kTaskbarClickAgeMs)) {
            // The down snapshot is only an authorization candidate. Invalidate
            // it now so dispatch must observe Explorer's post-input layout.
            taskbarClick_.point = input.pt;
            taskbarCache_.Invalidate();
            if (!PostMessageW(messageWindow_, kTaskbarClickMessage,
                              taskbarClick_.sequence, 0)) {
                ReplayTaskbarClick(taskbarClick_.downPoint, taskbarClick_.point);
            }
        } else {
            // The original click was swallowed while Explorer was being
            // checked. Return it to Explorer instead of silently eating it.
            ReplayTaskbarClick(taskbarClick_.downPoint, input.pt);
        }
        return true;
    }
    if (message == WM_MOUSEMOVE) {
        if (!taskbarClick_.hit || !PtInRect(&taskbarClick_.hit->physicalRect, input.pt)) {
            ClearTaskbarIntent();
        }
        return false;
    }
    ClearTaskbarIntent();
    if (message != WM_LBUTTONDOWN) return false;
    if (taskbarModifiers_ || trayMenuOpen_) {
        // A modified shell click stays with Explorer, but when it lands on a
        // managed taskbar button the record still shows why it was not claimed.
        RecordTaskbarClick(TaskbarStage::declined, input.pt);
        return false;
    }
    const auto now = GetTickCount64();
    const auto targets = taskbarTargets_;
    if (!targets || !IsFreshTaskbarSample(now, targets->observedAt, kTaskbarCensusAgeMs)) {
        RecordTaskbarClick(TaskbarStage::declined, input.pt);
        return false;
    }
    // No UIA, process access, census, waits or window identity queries here.
    try {
        const auto hit = taskbarCache_.TryHit(input.pt);
        if (!hit || !IsFreshTaskbarSample(now, hit->observedAtMs, kTaskbarButtonAgeMs)) {
            RecordTaskbarOutcome(TaskbarStage::declined, input.pt, hit ? hit : taskbar::Hit{},
                                 taskbar::MatchKind::NoMatch,
                                 core::TaskbarToggleAction::none, nullptr, 0,
                                 false, hit ? true : false);
            return false;
        }
        const auto match = taskbar::MatchManaged(*hit, targets->windows,
                                                 taskbarToggleCursor_);
        if (match.kind != decltype(match.kind)::UniqueCandidate || !match.hwnd ||
            !match.sessionToken ||
            match.action == core::TaskbarToggleAction::none) {
            RecordTaskbarOutcome(TaskbarStage::declined, input.pt, hit, match.kind,
                                 match.action, match.hwnd, match.sessionToken);
            return false;
        }
        if (++taskbarInputSequence_ == 0) ++taskbarInputSequence_;
        taskbarClick_ = {hit, targets, input.pt, input.pt, match.hwnd, targets->foreground,
                         match.sessionToken, taskbarInputSequence_, now, 0, match.action};
        taskbarToggleIntent_.Arm(reinterpret_cast<std::uint64_t>(match.hwnd),
                                 match.sessionToken, match.action, now);
        taskbarSwallowUp_ = true;
        RecordTaskbarOutcome(TaskbarStage::armed, input.pt, hit, match.kind, match.action,
                             match.hwnd, match.sessionToken);
        return true;
    } catch (...) {
        return false;
    }
}

void App::DispatchTaskbarClick(ULONG_PTR sequence) {
    if (!taskbarClick_.hit || taskbarClick_.sequence != sequence) return;
    if (taskbarSwallowUp_) {
        // Dispatch should never silently finish while the original physical
        // gesture is still suppressed. Replay it so Explorer receives the
        // click, then clear the suppression state.
        ReplayTaskbarClick(taskbarClick_.downPoint, taskbarClick_.point);
        return;
    }
    const auto click = taskbarClick_;
    const auto now = GetTickCount64();
    const auto postHit = taskbarCache_.TryHit(click.point);
    const bool postInputHit = postHit &&
        postHit->observedAtMs >= click.at &&
        IsFreshTaskbarSample(now, postHit->observedAtMs, kTaskbarButtonAgeMs) &&
        PtInRect(&postHit->physicalRect, click.point) &&
        SameTaskbarButton(*click.hit, *postHit);
    if (!postInputHit) {
        // The gesture is already suppressed, so Explorer is not going to see
        // it either way; say which half of the revalidation failed.
        const wchar_t* reason = !postHit ? L"post-input: no button observed at the click point"
            : postHit->observedAtMs < click.at ? L"post-input: observation predates the press"
            : !IsFreshTaskbarSample(now, postHit->observedAtMs, kTaskbarButtonAgeMs)
                ? L"post-input: observation older than the button window"
            : !PtInRect(&postHit->physicalRect, click.point)
                ? L"post-input: button moved away from the click point"
                : !SameTaskbarButton(*click.hit, *postHit)
                    ? L"post-input: button identity changed"
                    : L"post-input: rejected";
        RecordTaskbarOutcome(TaskbarStage::declined, click.point, postHit ? postHit : taskbar::Hit{},
                             taskbar::MatchKind::UniqueCandidate, click.action,
                             click.target, click.session, true, postHit ? true : false,
                             -1, false, reason);
        if (click.retryCount < kTaskbarClickMaxRetries &&
            IsFreshTaskbarSample(now, click.at, kTaskbarClickAgeMs)) {
            ++taskbarClick_.retryCount;
            if (!taskbarClickRetryTimerRegistered_) {
                taskbarClickRetryTimerRegistered_ = SetTimer(
                    messageWindow_, kTaskbarClickRetryTimerId,
                    kTaskbarClickRetryIntervalMs, nullptr) != 0;
                if (!taskbarClickRetryTimerRegistered_) {
                    Log(L"Taskbar click retry timer unavailable (%lu); handing the click back",
                        GetLastError());
                    ReplayTaskbarClick(click.downPoint, click.point);
                }
            }
        } else {
            Log(L"Taskbar click gave up after %u retries over %llu ms of post-input waiting",
                click.retryCount, GetTickCount64() - click.at);
            ReplayTaskbarClick(click.downPoint, click.point);
        }
        return;
    }
    const auto generation = taskbarCensusGeneration_;
    const auto inputSequence = taskbarInputSequence_;
    const auto captured = std::find_if(click.targets->windows.begin(), click.targets->windows.end(),
        [&](const auto& target) { return target.hwnd == click.target && target.sessionToken == click.session; });
    if (captured == click.targets->windows.end() ||
        !IsFreshTaskbarSample(GetTickCount64(), click.at, kTaskbarClickAgeMs)) {
        ReplayTaskbarClick(click.downPoint, click.point);
        return;
    }
    try {
        // Re-census before acting: a visible UNMANAGED sibling is equally capable
        // of turning a formerly unique button into a group. Match all windows.
        bool complete = false;
        const auto live = CaptureTaskbarTargets(complete);
        if (!complete) {
            ReplayTaskbarClick(click.downPoint, click.point);
            return;
        }
        const auto match = taskbar::MatchManaged(*postHit, live, taskbarToggleCursor_);
        const auto target = std::find_if(live.begin(), live.end(),
            [&](const auto& item) { return item.hwnd == click.target; });
        if (match.kind != decltype(match.kind)::UniqueCandidate ||
            match.hwnd != click.target || match.sessionToken != click.session ||
            match.action == core::TaskbarToggleAction::none ||
            target == live.end() || !SameTaskbarIdentity(captured->identity, target->identity)) {
            ReplayTaskbarClick(click.downPoint, click.point);
            return;
        }
        const auto shell = CaptureWindowProcessIdentity(postHit->taskbar);
        if (!shell || shell->processId != postHit->taskbarProcessId ||
            shell->processCreationTime != postHit->taskbarProcessCreationTime) {
            ReplayTaskbarClick(click.downPoint, click.point);
            return;
        }
        taskbar::WindowIdentity identity;
        if (FAILED(taskbar::QueryWindowIdentity(click.target, identity)) ||
            !SameTaskbarIdentity(captured->identity, identity) ||
            !windows_.ValidateEventToken(click.target, click.session,
                                         identity.processId, identity.processCreationTime,
                                         identity.executablePath) ||
            generation != taskbarCensusGeneration_ || inputSequence != taskbarInputSequence_ ||
            !IsFreshTaskbarSample(GetTickCount64(), click.at, kTaskbarClickAgeMs) ||
            !taskbarToggleIntent_.Consume(
                reinterpret_cast<std::uint64_t>(click.target), click.session,
                GetTickCount64(), match.action)) {
            ReplayTaskbarClick(click.downPoint, click.point);
            return;
        }
        // The taskbar click was physically swallowed, so an internal failure
        // must be replayed to Explorer instead of being silently consumed.
        // This can happen when the window is minimized or destroyed between
        // the identity revalidation above and the controller transition.
        if (!windows_.ToggleTaskbarFallback(click.target, click.session)) {
            ReplayTaskbarClick(click.downPoint, click.point);
            return;
        }
        taskbarToggleCursor_ = {click.target, click.session};
        RecordTaskbarOutcome(TaskbarStage::applied, click.point, click.hit, match.kind,
                             match.action, click.target, click.session);
        // Clear only after the guarded action. Clearing earlier increments the
        // input sequence and makes the final revalidation reject every click.
        ClearTaskbarIntent();
        InvalidateTaskbarTargets();
        RefreshTrayPresentation();
    } catch (...) {
        ReplayTaskbarClick(click.downPoint, click.point);
    }
}

bool App::RecordTaskbarClick(TaskbarStage stage, POINT point) noexcept {
    // Gate first: a click that never touched an observed taskbar is not
    // interesting, and this keeps the hook's added cost near zero for the
    // overwhelming majority of input.
    if (!taskbarCache_.InTaskbarBounds(point)) return false;
    const auto now = GetTickCount64();
    const auto targets = taskbarTargets_;
    const bool snapshotFresh = targets &&
        IsFreshTaskbarSample(now, targets->observedAt, kTaskbarCensusAgeMs);
    const auto snapshotAgeMs = targets && now >= targets->observedAt
        ? static_cast<long long>(now - targets->observedAt)
        : -1;
    // The button cache is independent of the census: query it even when the
    // census is stale, so the record tells the two failures apart.
    const auto hit = taskbarCache_.TryHit(point);
    const bool hitFresh = hit && IsFreshTaskbarSample(now, hit->observedAtMs, kTaskbarButtonAgeMs);
    if (!snapshotFresh || !hitFresh) {
        RecordTaskbarOutcome(stage, point, hit ? hit : taskbar::Hit{}, taskbar::MatchKind::NoMatch,
                             core::TaskbarToggleAction::none, nullptr, 0, snapshotFresh,
                             hit ? true : false, snapshotAgeMs, taskbarRefreshing_);
        return true;
    }
    const auto match = taskbar::MatchManaged(*hit, targets->windows, taskbarToggleCursor_);
    RecordTaskbarOutcome(stage, point, hit, match.kind, match.action, match.hwnd,
                         match.sessionToken, true, true, snapshotAgeMs, taskbarRefreshing_);
    return true;
}

void App::RecordTaskbarOutcome(TaskbarStage stage, POINT point, const taskbar::Hit& hit,
                               taskbar::MatchKind kind, core::TaskbarToggleAction action,
                               HWND target, ULONG_PTR session, bool snapshotFresh,
                               bool hitFound, long long snapshotAgeMs, bool censusRunning,
                               const wchar_t* reason) noexcept {
    taskbarDiagnostic_ = {stage, hit, kind, action, target, session, snapshotFresh, hitFound,
                          snapshotAgeMs, censusRunning, reason, point};
    if (messageWindow_) PostMessageW(messageWindow_, kTaskbarDiagnosticMessage, 0, 0);
}

void App::MarkTaskbarReplayed(POINT point) noexcept {
    taskbarDiagnostic_.stage = TaskbarStage::replayed;
    taskbarDiagnostic_.point = point;
    if (messageWindow_) PostMessageW(messageWindow_, kTaskbarDiagnosticMessage, 0, 0);
}

void App::LogTaskbarDiagnostic() {
    const auto& record = taskbarDiagnostic_;
    const wchar_t* stage = L"declined";
    switch (record.stage) {
        case TaskbarStage::armed: stage = L"armed"; break;
        case TaskbarStage::injected: stage = L"injected"; break;
        case TaskbarStage::applied: stage = L"applied"; break;
        case TaskbarStage::replayed: stage = L"replayed"; break;
        case TaskbarStage::declined: break;
    }
    const wchar_t* kind = L"NoMatch";
    switch (record.kind) {
        case taskbar::MatchKind::UnknownIdentity: kind = L"UnknownIdentity"; break;
        case taskbar::MatchKind::Ambiguous: kind = L"Ambiguous"; break;
        case taskbar::MatchKind::UniqueCandidate: kind = L"UniqueCandidate"; break;
        case taskbar::MatchKind::NoMatch: break;
    }
    const wchar_t* action = L"none";
    if (record.action == core::TaskbarToggleAction::expand) action = L"expand";
    else if (record.action == core::TaskbarToggleAction::collapse) action = L"collapse";
    Log(L"Taskbar click %ld,%ld: stage=%ls snapshot=%ls age=%lldms census=%ls hit=%ls kind=%ls action=%ls "
        L"target=%p session=%llu key=[%ls] name=[%ls]",
        record.point.x, record.point.y, stage,
        record.snapshotFresh ? L"fresh" : L"stale", record.snapshotAgeMs,
        record.censusRunning ? L"running" : L"idle", record.hitFound ? L"yes" : L"no",
        kind, action, record.target, static_cast<unsigned long long>(record.session),
        record.hit ? record.hit->automationId.c_str() : L"",
        record.hit ? record.hit->name.c_str() : L"");
    if (record.reason[0] != L'\0') Log(L"Taskbar click reason: %ls", record.reason);
}

void App::ReplayTaskbarClick(POINT downPoint, POINT upPoint) noexcept {
    // Clear the native intent before replaying so injected events cannot
    // re-enter the guarded toggle path. The low-level hook recognizes these
    // events as injected and lets them continue to Explorer.
    ClearTaskbarIntent();
    taskbarSwallowUp_ = false;
    // A click Ledge physically swallowed and then handed back is the one
    // outcome a user reads as "the click went somewhere else"; keep its
    // decision details in the log alongside the replay point.
    MarkTaskbarReplayed(upPoint);

    const int virtualLeft = GetSystemMetrics(SM_XVIRTUALSCREEN);
    const int virtualTop = GetSystemMetrics(SM_YVIRTUALSCREEN);
    const int virtualWidth = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
    const int virtualHeight = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
    const auto absoluteX = [virtualLeft, virtualWidth](LONG x) {
        return static_cast<LONG>(MulDiv(x - virtualLeft, 65535, virtualWidth - 1));
    };
    const auto absoluteY = [virtualTop, virtualHeight](LONG y) {
        return static_cast<LONG>(MulDiv(y - virtualTop, 65535, virtualHeight - 1));
    };
    constexpr DWORD kAbsoluteMove = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    INPUT inputs[4]{};
    inputs[0].type = INPUT_MOUSE;
    inputs[0].mi.dx = absoluteX(downPoint.x);
    inputs[0].mi.dy = absoluteY(downPoint.y);
    inputs[0].mi.dwFlags = kAbsoluteMove;
    inputs[1].type = INPUT_MOUSE;
    inputs[1].mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
    inputs[2].type = INPUT_MOUSE;
    inputs[2].mi.dx = absoluteX(upPoint.x);
    inputs[2].mi.dy = absoluteY(upPoint.y);
    inputs[2].mi.dwFlags = kAbsoluteMove;
    inputs[3].type = INPUT_MOUSE;
    inputs[3].mi.dwFlags = MOUSEEVENTF_LEFTUP;

    if (SendInput(static_cast<UINT>(_countof(inputs)), inputs, sizeof(INPUT)) != _countof(inputs)) {
        Log(L"Could not replay a swallowed taskbar click: %lu", GetLastError());
    }
}

void CALLBACK App::TaskbarCensusEventProc(HWINEVENTHOOK, DWORD event, HWND window,
                                         LONG objectId, LONG childId, DWORD, DWORD) {
    if (!g_app || objectId != OBJID_WINDOW || childId != CHILDID_SELF) return;
    if (event != EVENT_OBJECT_CREATE && event != EVENT_OBJECT_DESTROY &&
        event != EVENT_OBJECT_SHOW && event != EVENT_OBJECT_HIDE &&
        event != EVENT_OBJECT_NAMECHANGE) return;
    // The census enumerates top-level windows only. Child controls show,
    // hide and rename constantly (terminals, browsers); they cannot change a
    // taskbar button. A destroyed HWND usually can no longer be classified;
    // its style then reads as zero, so the destroy invalidates.
    if (event != EVENT_OBJECT_DESTROY &&
        (!window || GetAncestor(window, GA_ROOT) != window)) return;
    // Only a caption the census could read matters. Tooltips, menus and
    // Explorer's hover preview show and hide constantly without ever owning a
    // button; letting them drop the census left a click right after the
    // preview appeared with no census to match against.
    if (event == EVENT_OBJECT_NAMECHANGE ? !TaskbarCensusCanSee(window)
                                         : !CanOwnTaskbarButton(window)) return;
    g_app->InvalidateTaskbarTargets(true);
}

int App::RunMaintenance(const std::wstring& expectedRoot) {
    constexpr DWORD kSendTimeoutMs = 5000;
    constexpr DWORD kExitTimeoutMs = 10000;

    const auto helperIdentity = maintenance::QueryProcessIdentity(GetCurrentProcessId());
    if (!helperIdentity) return static_cast<int>(maintenance::ExitCode::unknown);
    const std::wstring root = expectedRoot.empty()
        ? std::filesystem::path(helperIdentity->imagePath).parent_path().wstring()
        : expectedRoot;
    std::error_code scopeError;
    const auto modernBinary = std::filesystem::path(root) / L"Ledge.exe";
    const auto legacyBinary = std::filesystem::path(root) / L"LedgeNative.exe";
    const bool hasModernBinary = std::filesystem::is_regular_file(modernBinary, scopeError);
    const bool modernError = static_cast<bool>(scopeError);
    scopeError.clear();
    const bool hasLegacyBinary = std::filesystem::is_regular_file(legacyBinary, scopeError);
    if ((modernError && !hasLegacyBinary) || (scopeError && !hasModernBinary) ||
        (!hasModernBinary && !hasLegacyBinary)) {
        // A staged helper must name an existing installation. Fresh installs
        // skip maintenance; never replay shared journals for a missing scope.
        return static_cast<int>(maintenance::ExitCode::unsupportedResident);
    }

    HWND resident = FindWindowW(kMessageClass, L"LedgeNative");
    if (!resident) {
        // Initialize creates this singleton before its HWND. Existence, not
        // mutex ownership, is the admission contract used by normal startup.
        HANDLE guard = CreateMutexW(nullptr, FALSE, kInstanceMutexName);
        const DWORD guardError = GetLastError();
        if (!guard) return static_cast<int>(maintenance::ExitCode::unknown);
        if (guardError == ERROR_ALREADY_EXISTS) {
            CloseHandle(guard);
            return static_cast<int>(maintenance::ExitCode::unsupportedResident);
        }
        const auto summary = windows_.ReplayPendingForMaintenance();
        CloseHandle(guard);
        return static_cast<int>(maintenance::ExitCodeForReply(
            maintenance::ReplyForSummary(summary)));
    }

    DWORD residentPid = 0;
    if (GetWindowThreadProcessId(resident, &residentPid) == 0 || residentPid == 0 ||
        residentPid == GetCurrentProcessId()) {
        return static_cast<int>(maintenance::ExitCode::unknown);
    }
    const auto expected = maintenance::QueryProcessIdentity(residentPid);
    if (!expected) return static_cast<int>(maintenance::ExitCode::unknown);
    if (helperIdentity->sessionId != expected->sessionId) {
        return static_cast<int>(maintenance::ExitCode::unknown);
    }
    const auto residentName = std::filesystem::path(expected->imagePath).filename().wstring();
    const bool supportedResidentName =
        CompareStringOrdinal(residentName.c_str(), -1, L"Ledge.exe", -1, TRUE) == CSTR_EQUAL ||
        CompareStringOrdinal(residentName.c_str(), -1, L"LedgeNative.exe", -1, TRUE) == CSTR_EQUAL;
    if (!IsMaintenanceBinaryAtRoot(expected->imagePath, root) || !supportedResidentName) {
        // A singleton from another checkout must never receive a maintenance
        // command intended for this installer transaction.
        return static_cast<int>(maintenance::ExitCode::unsupportedResident);
    }

    HANDLE process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
                                 FALSE, residentPid);
    if (!process) return static_cast<int>(maintenance::ExitCode::unknown);
    const auto rechecked = maintenance::QueryProcessIdentity(residentPid);
    if (!rechecked || !maintenance::SameProcess(*expected, *rechecked)) {
        CloseHandle(process);
        return static_cast<int>(maintenance::ExitCode::unknown);
    }

    COPYDATASTRUCT request{};
    request.dwData = maintenance::kRequestCopyDataId;
    request.cbData = sizeof(maintenance::kRequestPayload);
    request.lpData = const_cast<wchar_t*>(maintenance::kRequestPayload);
    DWORD_PTR rawReply = 0;
    const LRESULT delivered = SendMessageTimeoutW(
        resident, WM_COPYDATA, static_cast<WPARAM>(GetCurrentProcessId()),
        reinterpret_cast<LPARAM>(&request), SMTO_ABORTIFHUNG | SMTO_BLOCK,
        kSendTimeoutMs, &rawReply);
    if (!delivered) {
        CloseHandle(process);
        return static_cast<int>(maintenance::ExitCode::timeout);
    }

    const auto reply = static_cast<maintenance::Reply>(static_cast<LRESULT>(rawReply));
    if (!maintenance::IsSafeReply(reply)) {
        const auto exitCode = maintenance::ExitCodeForReply(reply);
        CloseHandle(process);
        return static_cast<int>(exitCode == maintenance::ExitCode::safe
                                    ? maintenance::ExitCode::unsupportedResident
                                    : exitCode);
    }

    const DWORD waitState = WaitForSingleObject(process, kExitTimeoutMs);
    if (waitState != WAIT_OBJECT_0) {
        CloseHandle(process);
        return waitState == WAIT_TIMEOUT
                   ? static_cast<int>(maintenance::ExitCode::timeout)
                   : static_cast<int>(maintenance::ExitCode::unknown);
    }
    DWORD processExitCode = STILL_ACTIVE;
    const bool exitRead = GetExitCodeProcess(process, &processExitCode) != FALSE;
    CloseHandle(process);
    if (!exitRead || processExitCode != EXIT_SUCCESS) {
        return static_cast<int>(maintenance::ExitCode::unknown);
    }
    return static_cast<int>(maintenance::ExitCode::safe);
}

maintenance::Reply App::HandleMaintenanceRequest(WPARAM senderProcessId,
                                                  const COPYDATASTRUCT* data) {
    if (!data || data->dwData != maintenance::kRequestCopyDataId ||
        data->cbData != sizeof(maintenance::kRequestPayload) || !data->lpData ||
        std::memcmp(data->lpData, maintenance::kRequestPayload,
                    sizeof(maintenance::kRequestPayload)) != 0) {
        return maintenance::Reply::invalid;
    }

    const auto sender = maintenance::QueryProcessIdentity(
        static_cast<DWORD>(senderProcessId));
    const auto resident = maintenance::QueryProcessIdentity(GetCurrentProcessId());
    if (!sender || !resident || sender->sessionId != resident->sessionId ||
        sender->creationTime == 0) {
        return maintenance::Reply::invalid;
    }
    const auto senderName = std::filesystem::path(sender->imagePath).filename().wstring();
    const auto residentName = std::filesystem::path(resident->imagePath).filename().wstring();
    const bool senderIsLegacyHelper =
        CompareStringOrdinal(senderName.c_str(), -1, L"LedgeNative.exe", -1, TRUE) == CSTR_EQUAL;
    const bool residentIsSupported =
        CompareStringOrdinal(residentName.c_str(), -1, L"Ledge.exe", -1, TRUE) == CSTR_EQUAL ||
        CompareStringOrdinal(residentName.c_str(), -1, L"LedgeNative.exe", -1, TRUE) == CSTR_EQUAL;
    if (!senderIsLegacyHelper || !residentIsSupported) {
        return maintenance::Reply::invalid;
    }
    if (maintenanceMode_ || IsEmbeddedSettingsOpen() ||
        embeddedSettingsLaunchPending_) {
        return maintenance::Reply::blocked;
    }

    maintenanceMode_ = true;
    Update::SetShutdownAllowed(false);
    windows_.SetMaintenanceMode(true);
    UnregisterConfiguredHotkeys();
    const auto summary = windows_.RestoreAllForMaintenance();
    const auto reply = maintenance::ReplyForSummary(summary);
    if (maintenance::IsSafeReply(reply)) {
        PostQuitMessage(0);
        return reply;
    }

    // A blocked restore must not strand the resident in maintenance mode. The
    // caller receives the fail-closed result and may fix the cause then retry.
    maintenanceMode_ = false;
    windows_.SetMaintenanceMode(false);
    if (configLoaded_) hotkeysActive_ = RegisterConfiguredHotkeys();
    return reply;
}

int App::Run(HINSTANCE /*instance*/, int /*showCommand*/, PWSTR commandLine) {
    const auto maintenanceCommand = maintenance::ParseCommandLine(commandLine);
    if (!maintenanceCommand.valid || !maintenanceCommand.maintenance) {
        // LedgeNative.exe is retained solely as the installer maintenance
        // helper. Normal resident hosting belongs to the WinUI Ledge.exe
        // process and is provided by LedgeNative.dll.
        return static_cast<int>(maintenanceCommand.valid
                                    ? maintenance::ExitCode::unsupportedResident
                                    : maintenance::ExitCode::invalidRequest);
    }
    return RunMaintenance(maintenanceCommand.maintenanceRoot);
}

bool App::Initialize(HINSTANCE instance) {
    instance_ = instance;
    g_app = this;
    taskbarCreatedMessage_ = RegisterWindowMessageW(L"TaskbarCreated");
    settingsRequestMessage_ = RegisterWindowMessageW(L"Ledge.Native.OpenSettings.v1");
    if (settingsRequestMessage_ == 0) {
        Log(L"RegisterWindowMessageW(settings request) failed: %lu", GetLastError());
    }

    instanceMutex_ = CreateMutexW(nullptr, TRUE, kInstanceMutexName);
    if (!instanceMutex_) {
        Log(L"CreateMutexW(instance) failed: %lu", GetLastError());
        return false;
    }
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        Log(L"Another LedgeNative instance is already running");
        CloseHandle(instanceMutex_);
        instanceMutex_ = nullptr;
        duplicateInstance_ = true;
        if (settingsRequested_ && ForwardSettingsRequestToExistingInstance()) {
            duplicateRequestDelivered_ = true;
            return false;
        }
        if (backgroundRequested_) {
            // This copy came from the HKCU Run entry this app writes itself.
            // Windows can restart apps after an update or a sign-in, so an
            // autostart copy can legitimately race an instance that is already
            // running: never put a modal box on the desktop for that.
            Log(L"Ignoring a duplicate background start");
            return false;
        }
        const auto dialog = strings::DialogText(strings::Dialog::alreadyRunning, DialogLanguage());
        MessageBoxW(nullptr, dialog.body, dialog.title,
                    MB_OK | MB_ICONINFORMATION | MB_TOPMOST);
        return false;
    }

    if (!SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)) {
        const DWORD dpiError = GetLastError();
        // ERROR_ACCESS_DENIED means the awareness was already fixed before this
        // process reached us - a compatibility shim on the EXE (AppCompatFlags
        // "替代高 DPI 缩放行为") or an injecting module. Treating that as a
        // startup failure bricked the tray app with no way out. DPI_AWARENESS
        // only separates unaware / system / per-monitor, and per-monitor is
        // what this controller's geometry needs (V1 and V2 alike).
        const DPI_AWARENESS current =
            GetAwarenessFromDpiAwarenessContext(GetThreadDpiAwarenessContext());
        if (current != DPI_AWARENESS_PER_MONITOR_AWARE) {
            Log(L"SetProcessDpiAwarenessContext failed: %lu (current awareness %d)",
                dpiError, static_cast<int>(current));
            startupFailureDetail_ = strings::DpiFailureDetail(DialogLanguage());
            return false;
        }
        Log(L"DPI awareness was already set to per-monitor; continuing");
    }

    WNDCLASSEXW klass{sizeof(WNDCLASSEXW)};
    klass.hInstance = instance_;
    klass.lpfnWndProc = &App::MessageWindowProc;
    klass.lpszClassName = kMessageClass;
    if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        Log(L"RegisterClassExW(message window) failed: %lu", GetLastError());
        return false;
    }

    messageWindow_ = CreateWindowExW(WS_EX_TOOLWINDOW, kMessageClass, L"LedgeNative", WS_POPUP,
                                     -100, -100, 1, 1, nullptr, nullptr, instance_, this);
    if (!messageWindow_) {
        Log(L"CreateWindowExW(message host) failed: %lu", GetLastError());
        return false;
    }

    // Session notifications are optional on older or restricted Windows
    // environments. Resolve them dynamically so the native target does not
    // acquire another link-time dependency just to close a drag cleanly when
    // an RDP/logon session changes.
    wtsApi_ = LoadLibraryW(L"Wtsapi32.dll");
    if (wtsApi_) {
        const auto registerSession = reinterpret_cast<WtsRegisterSessionNotification>(
            GetProcAddress(wtsApi_, "WTSRegisterSessionNotification"));
        if (registerSession && registerSession(messageWindow_, NOTIFY_FOR_THIS_SESSION)) {
            sessionNotificationsRegistered_ = true;
        } else {
            Log(L"WTSRegisterSessionNotification unavailable: %lu", GetLastError());
        }
    } else {
        Log(L"Wtsapi32.dll unavailable; session-boundary move recovery is limited");
    }

    const auto configStatus = config_.LoadWithStatus(configPath_);
    if (configStatus == AppConfig::LoadStatus::unreadable) {
        Log(L"Configuration is not readable; refusing to overwrite %ls", configPath_.c_str());
        // Refusing to overwrite is deliberate, but a silent refusal left the
        // tray app unusable with no hint: name the file and the two things a
        // user can actually fix.
        startupFailureDetail_ = strings::UnreadableConfigDetail(DialogLanguage(), configPath_.wstring());
        return false;
    }
    configLoaded_ = true;
    if (configStatus == AppConfig::LoadStatus::missing) {
        Log(L"No existing config found; using macOS-compatible interaction defaults");
        if (!config_.Save(configPath_)) {
            Log(L"Could not persist config defaults to %ls", configPath_.c_str());
        }
    } else if (!config_.Save(configPath_)) {
        // LoadWithStatus intentionally treats the per-user Run entry as the
        // source of truth for launchAtLogin. Rewrite the file once at startup
        // so the WinUI companion cannot display a stale login-item value.
        Log(L"Could not synchronize effective config to %ls", configPath_.c_str());
    }
    committedConfig_ = config_;
    if (!windows_.Initialize(instance_, messageWindow_)) {
        return false;
    }
    hotkeysActive_ = RegisterConfiguredHotkeys();
    // Seed the reported status, so Settings can explain a global hotkey that
    // another application owns on its very first load instead of only after
    // the next write.
    lastApplyResult_ = (hotkeysActive_ || !HotkeysRequested(config_))
        ? settings_protocol::SettingsApplyResult::applied
        : settings_protocol::SettingsApplyResult::appliedHotkeysUnavailable;

    constexpr DWORD hookFlags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
    foregroundHook_ = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, nullptr,
                                       &App::WinEventProc, 0, 0, hookFlags);
    if (!foregroundHook_) {
        Log(L"SetWinEventHook(foreground) failed: %lu", GetLastError());
        return false;
    }
    // These bounded system-event ranges are wake-up hints only. The
    // WindowController remains authoritative and re-reads foreground, owner,
    // process and GUI-thread state on the app thread. Hook failure is therefore
    // non-fatal: the existing timer continues to reconcile activity.
    menuLifecycleHook_ = SetWinEventHook(EVENT_SYSTEM_MENUSTART,
                                         EVENT_SYSTEM_MENUPOPUPEND, nullptr,
                                         &App::WinEventProc, 0, 0, hookFlags);
    if (!menuLifecycleHook_) {
        Log(L"SetWinEventHook(menu lifecycle) unavailable: %lu", GetLastError());
    }
    dialogLifecycleHook_ = SetWinEventHook(EVENT_SYSTEM_DIALOGSTART,
                                           EVENT_SYSTEM_DIALOGEND, nullptr,
                                           &App::WinEventProc, 0, 0, hookFlags);
    if (!dialogLifecycleHook_) {
        Log(L"SetWinEventHook(dialog lifecycle) unavailable: %lu", GetLastError());
    }
    captureLifecycleHook_ = SetWinEventHook(EVENT_SYSTEM_CAPTURESTART,
                                            EVENT_SYSTEM_CAPTUREEND, nullptr,
                                            &App::WinEventProc, 0, 0, hookFlags);
    if (!captureLifecycleHook_) {
        Log(L"SetWinEventHook(capture lifecycle) unavailable: %lu", GetLastError());
    }
    destroyHook_ = SetWinEventHook(EVENT_OBJECT_DESTROY, EVENT_OBJECT_DESTROY, nullptr,
                                   &App::WinEventProc, 0, 0, hookFlags);
    if (!destroyHook_) {
        Log(L"SetWinEventHook(destroy) failed: %lu", GetLastError());
        return false;
    }
    moveSizeStartHook_ = SetWinEventHook(EVENT_SYSTEM_MOVESIZESTART, EVENT_SYSTEM_MOVESIZESTART,
                                         nullptr, &App::WinEventProc, 0, 0, hookFlags);
    if (!moveSizeStartHook_) {
        Log(L"SetWinEventHook(move/size start) failed: %lu", GetLastError());
        return false;
    }
    moveSizeHook_ = SetWinEventHook(EVENT_SYSTEM_MOVESIZEEND, EVENT_SYSTEM_MOVESIZEEND, nullptr,
                                    &App::WinEventProc, 0, 0, hookFlags);
    if (!moveSizeHook_) {
        Log(L"SetWinEventHook(move/size end) failed: %lu", GetLastError());
        return false;
    }
    minimizeStartHook_ = SetWinEventHook(EVENT_SYSTEM_MINIMIZESTART,
                                          EVENT_SYSTEM_MINIMIZESTART, nullptr,
                                          &App::WinEventProc, 0, 0, hookFlags);
    if (!minimizeStartHook_) {
        Log(L"SetWinEventHook(minimize start) unavailable: %lu", GetLastError());
    }
    desktopSwitchHook_ = SetWinEventHook(EVENT_SYSTEM_DESKTOPSWITCH,
                                          EVENT_SYSTEM_DESKTOPSWITCH, nullptr,
                                          &App::WinEventProc, 0, 0, hookFlags);
    if (!desktopSwitchHook_) {
        Log(L"SetWinEventHook(desktop switch) unavailable: %lu", GetLastError());
    }

    // Do not cache a raw HWND before its destroy hook is installed.
    RememberUsableForeground(GetForegroundWindow());
    wchar_t hostPath[32768]{};
    const DWORD hostLength = GetModuleFileNameW(nullptr, hostPath, 32768);
    if (hostLength > 0 && hostLength < 32768) {
        taskbarHookStarted_ = taskbarHookBridge_.Start(messageWindow_,
            std::filesystem::path(hostPath).parent_path() / L"LedgeTaskbarHook.dll",
            &App::CommitTaskbarHookClick, this);
        Log(L"Taskbar semantic bridge started=%d (remote install requires ACK)",
            taskbarHookStarted_ ? 1 : 0);
    }


    const HRESULT taskbarComResult = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    taskbarComInitialized_ = SUCCEEDED(taskbarComResult);
    if (!taskbarComInitialized_) {
        Log(L"CoInitializeEx(taskbar STA) failed: HRESULT=0x%08lX",
            static_cast<unsigned long>(taskbarComResult));
    } else {
        Log(L"CoInitializeEx(taskbar STA) succeeded: HRESULT=0x%08lX",
            static_cast<unsigned long>(taskbarComResult));
        const bool taskbarCacheStarted = taskbarCache_.Start();
        if (!taskbarCacheStarted) {
            Log(L"Taskbar cache Start failed");
        } else {
            Log(L"Taskbar cache Start succeeded");
        }
        if (taskbarCacheStarted) {
            constexpr int modifiers[] = {VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL,
                                          VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN};
            for (unsigned int index = 0; index < 8; ++index) {
                if (GetAsyncKeyState(modifiers[index]) & 0x8000) taskbarModifiers_ |= 1u << index;
            }
            // Two exact ranges, not CREATE..NAMECHANGE: that span also holds
            // LOCATIONCHANGE, FOCUS, SELECTION and STATECHANGE, so every
            // system-wide cursor move and window drag was marshalled into
            // this process only to be discarded by the callback.
            taskbarCensusHook_ = SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_HIDE,
                nullptr, &App::TaskbarCensusEventProc, 0, 0, WINEVENT_OUTOFCONTEXT);
            if (taskbarCensusHook_) {
                taskbarCensusNameHook_ = SetWinEventHook(EVENT_OBJECT_NAMECHANGE,
                    EVENT_OBJECT_NAMECHANGE, nullptr, &App::TaskbarCensusEventProc, 0, 0,
                    WINEVENT_OUTOFCONTEXT);
            }
            if (!taskbarCensusHook_ || !taskbarCensusNameHook_) {
                const DWORD censusHookLastError = GetLastError();
                // Captions disambiguate same-AppID buttons. Without either
                // half the census cannot stay current, so treat both as absent.
                if (taskbarCensusHook_) UnhookWinEvent(taskbarCensusHook_);
                taskbarCensusHook_ = nullptr;
                Log(L"SetWinEventHook(taskbar census) failed: GetLastError=%lu",
                    censusHookLastError);
            }
            keyboardInputHook_ = SetWindowsHookExW(WH_KEYBOARD_LL, &App::KeyboardInputProc, instance_, 0);
            if (!keyboardInputHook_) {
                const DWORD keyboardHookLastError = GetLastError();
                Log(L"SetWindowsHookExW(keyboard input) failed: GetLastError=%lu",
                    keyboardHookLastError);
            }
            mouseInputHook_ = SetWindowsHookExW(WH_MOUSE_LL, &App::MouseInputProc, instance_, 0);
            if (!mouseInputHook_) {
                const DWORD mouseHookLastError = GetLastError();
                Log(L"SetWindowsHookExW(mouse input) failed: GetLastError=%lu",
                    mouseHookLastError);
            }
            if (taskbarCensusHook_ && keyboardInputHook_ && mouseInputHook_) {
                Log(L"Taskbar hooks installed; UIA hit testing and physical clicks not validated");
            }
        }
    }
    if (!taskbarCensusHook_ || !keyboardInputHook_ || !mouseInputHook_) {
        Log(L"Taskbar interception unavailable; input remains with Explorer");
    }
    RefreshTaskbarTargets();

    // Seed the display baseline so the first WM_SETTINGCHANGE is a real diff and
    // not a false boundary. If this read fails, the snapshot stays invalid and
    // the first later success is conservatively treated as a boundary.
    if (auto topology = CaptureDisplayTopology()) {
        displayTopology_ = std::move(*topology);
        displayTopologyValid_ = true;
    }

    if (!UpdateTimerCadence()) return false;

    if (!tray_.Create(messageWindow_, instance_)) {
        // Explorer can restart after the process has already initialized.
        // A missing notification-area icon must not terminate the resident
        // controller; the taskbar-created retry will recreate it later.
        trayNotice_ = strings::TrayText(strings::TrayLabel::shellIconWaiting, DialogLanguage());
        Log(L"Tray icon unavailable during startup; retry scheduled");
        ScheduleTrayReadd();
    } else {
        RefreshTrayPresentation();
    }
    if (hotkeysActive_) {
        Log(L"Started; configured reveal/stow hotkeys and tray interaction are active");
    } else {
        Log(L"Started; tray interaction is active, but configured hotkeys are unavailable");
    }
    return true;
}

bool App::Shutdown() {
    taskbarHookBridge_.Stop();
    taskbarHookStarted_ = false;
    if (embeddedMode_ && (IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_)) {
        Log(L"Shutdown refused while embedded Settings is open or pending");
        return false;
    }
    if (mouseInputHook_) UnhookWindowsHookEx(mouseInputHook_);
    if (keyboardInputHook_) UnhookWindowsHookEx(keyboardInputHook_);
    if (taskbarCensusHook_) UnhookWinEvent(taskbarCensusHook_);
    if (taskbarCensusNameHook_) UnhookWinEvent(taskbarCensusNameHook_);
    mouseInputHook_ = nullptr;
    keyboardInputHook_ = nullptr;
    taskbarCensusHook_ = nullptr;
    taskbarCensusNameHook_ = nullptr;
    InvalidateTaskbarTargets();
    taskbarCache_.Stop();
    if (foregroundHook_) UnhookWinEvent(foregroundHook_);
    if (menuLifecycleHook_) UnhookWinEvent(menuLifecycleHook_);
    if (dialogLifecycleHook_) UnhookWinEvent(dialogLifecycleHook_);
    if (captureLifecycleHook_) UnhookWinEvent(captureLifecycleHook_);
    if (destroyHook_) UnhookWinEvent(destroyHook_);
    if (moveSizeStartHook_) UnhookWinEvent(moveSizeStartHook_);
    if (moveSizeHook_) UnhookWinEvent(moveSizeHook_);
    if (minimizeStartHook_) UnhookWinEvent(minimizeStartHook_);
    if (desktopSwitchHook_) UnhookWinEvent(desktopSwitchHook_);
    foregroundHook_ = nullptr;
    menuLifecycleHook_ = nullptr;
    dialogLifecycleHook_ = nullptr;
    captureLifecycleHook_ = nullptr;
    destroyHook_ = nullptr;
    moveSizeStartHook_ = nullptr;
    moveSizeHook_ = nullptr;
    minimizeStartHook_ = nullptr;
    desktopSwitchHook_ = nullptr;
    InterlockedExchange(&applicationActivityRefreshPending_, FALSE);
    pendingMoves_.clear();
    moveSequences_.clear();
    moveEventTokens_.clear();
    moveIdentities_.clear();
    destroyEventGenerations_.clear();
    moveMouseDrag_.clear();
    if (timerRegistered_ && messageWindow_) KillTimer(messageWindow_, kWindowTimerId);
    timerRegistered_ = false;
    windowTimerIntervalMs_ = 0;
    CancelTrayReadd();
    if (geometrySettleTimerRegistered_ && messageWindow_) {
        KillTimer(messageWindow_, kGeometrySettleTimerId);
    }
    geometrySettleTimerRegistered_ = false;
    if (sessionNotificationsRegistered_ && wtsApi_) {
        const auto unregisterSession = reinterpret_cast<WtsUnregisterSessionNotification>(
            GetProcAddress(wtsApi_, "WTSUnRegisterSessionNotification"));
        if (!unregisterSession || !unregisterSession(messageWindow_)) {
            Log(L"WTSUnRegisterSessionNotification failed: %lu", GetLastError());
        }
    }
    sessionNotificationsRegistered_ = false;
    if (wtsApi_) FreeLibrary(wtsApi_);
    wtsApi_ = nullptr;
    if (timerResolutionRaised_) {
        timeEndPeriod(1);
        timerResolutionRaised_ = false;
    }
    const bool settingsCompanionStopped = !IsEmbeddedSettingsOpen();
    if (!settingsCompanionStopped) {
        Log(L"Shutdown refused while the registered WinUI settings window is still open");
    }
    const bool allWindowsRestored = windows_.Shutdown();
    if (!allWindowsRestored) {
        Log(L"Shutdown completed with one or more managed windows not restored; rescue records were retained");
        if (!maintenanceMode_) {
            const auto dialog = strings::DialogText(strings::Dialog::restoreFailed, DialogLanguage());
            MessageBoxW(nullptr, dialog.body, dialog.title,
                        MB_OK | MB_ICONWARNING | MB_TOPMOST);
        }
    }
    UnregisterConfiguredHotkeys();
    if (configLoaded_ && !duplicateInstance_ && !configPath_.empty() &&
        !config_.Save(configPath_)) {
        Log(L"Could not save config during shutdown: %ls", configPath_.c_str());
    }
    configLoaded_ = false;
    // Stop WinSparkle before the tray process exits; it may still own an update
    // flow (download/install) that must not be cut off halfway.
    Update::Cleanup();
    tray_.Destroy();
    if (messageWindow_) DestroyWindow(messageWindow_);
    messageWindow_ = nullptr;
    lastUsableForeground_.Clear();
    if (instanceMutex_) CloseHandle(instanceMutex_);
    instanceMutex_ = nullptr;
    taskbarCreatedMessage_ = 0;
    settingsRequestMessage_ = 0;
    settingsRequested_ = false;
    settingsRequestAccepted_ = false;
    duplicateRequestDelivered_ = false;
    instance_ = nullptr;
    g_app = nullptr;
    if (taskbarComInitialized_) CoUninitialize();
    taskbarComInitialized_ = false;
    embeddedSettingsOpen_.store(false, std::memory_order_release);
    embeddedStopPending_.store(false, std::memory_order_release);
    embeddedSettingsLaunchPending_ = false;
    embeddedSettingsWindow_ = nullptr;
    embeddedSettingsProcessId_ = 0;
    embeddedCloseRequestSent_ = false;
    embeddedStopRequested_ = false;
    return allWindowsRestored && settingsCompanionStopped;
}

bool App::RegisterConfiguredHotkeys() {
    return RegisterConfiguredHotkeys(config_);
}

bool App::RegisterConfiguredHotkeys(const AppConfig& candidate) {
    UnregisterConfiguredHotkeys();
    if (!messageWindow_) return false;

    // RegisterHotKey is not transactional: if the second call fails, leaving
    // the first action active creates a misleading half-working configuration.
    // Reject an internal collision up front and roll back an OS-level failure
    // below so settings always describe the shortcuts that are actually live.
    if (HotkeysConflict(candidate)) {
        Log(L"Reveal and stow hotkeys conflict; leaving both unregistered");
        return false;
    }

    bool registrationFailed = false;
    if (candidate.revealHotkeyEnabled) {
        if (RegisterHotKey(messageWindow_, kRevealHotkeyId,
                           candidate.revealHotkeyModifiers | MOD_NOREPEAT,
                           candidate.revealHotkeyVirtualKey)) {
            revealHotkeyRegistered_ = true;
        } else {
            Log(L"RegisterHotKey(reveal) failed: %lu", GetLastError());
            registrationFailed = true;
        }
    }
    if (candidate.stowHotkeyEnabled) {
        if (RegisterHotKey(messageWindow_, kStowHotkeyId,
                           candidate.stowHotkeyModifiers | MOD_NOREPEAT,
                           candidate.stowHotkeyVirtualKey)) {
            stowHotkeyRegistered_ = true;
        } else {
            Log(L"RegisterHotKey(stow) failed: %lu", GetLastError());
            registrationFailed = true;
        }
    }
    if (registrationFailed) {
        // A configuration with one silently missing action is worse than no
        // shortcut at all: the settings page would describe a state the app
        // cannot actually provide. Roll back both registrations together.
        UnregisterConfiguredHotkeys();
        return false;
    }
    return true;
}

void App::UnregisterConfiguredHotkeys() {
    if (!messageWindow_) return;
    if (revealHotkeyRegistered_) UnregisterHotKey(messageWindow_, kRevealHotkeyId);
    if (stowHotkeyRegistered_) UnregisterHotKey(messageWindow_, kStowHotkeyId);
    revealHotkeyRegistered_ = false;
    stowHotkeyRegistered_ = false;
}

settings_protocol::SettingsApplyResult App::ApplyConfig(const AppConfig& candidate) {
    using settings_protocol::SettingsApplyResult;
    if (!configLoaded_) return SettingsApplyResult::rejectedNotReady;

    // The last successfully applied snapshot is the rollback source. The
    // WinUI companion supplies an independent candidate, and Native commits
    // the runtime side effects and config file as one transaction.
    AppConfig previous = committedConfig_;
    const bool previousLaunchAtLogin = IsLaunchAtLoginEnabled();
    previous.launchAtLogin = previousLaunchAtLogin;

    AppConfig effectiveCandidate = candidate;
    const bool desiredLaunchAtLogin = effectiveCandidate.launchAtLogin;

    // A system-wide resource another process owns must not veto an unrelated
    // setting. Only a value the user actually changed can reject the write:
    // the previous hotkey pair and login item stay live, and the apply reports
    // a warning instead of pretending the whole payload was refused.
    const bool hotkeysChanged =
        !SameHotkeyConfiguration(candidate, committedConfig_);
    const bool launchAtLoginChanged =
        desiredLaunchAtLogin != committedConfig_.launchAtLogin;
    bool hotkeysUnavailable = false;
    bool hotkeysTouched = false;
    bool launchAtLoginUnavailable = false;

    const auto restorePreviousRuntime = [&]() noexcept {
        bool launchAtLoginRestored = true;
        if (IsLaunchAtLoginEnabled() != previousLaunchAtLogin) {
            launchAtLoginRestored = SetLaunchAtLoginEnabled(previousLaunchAtLogin) &&
                                    IsLaunchAtLoginEnabled() == previousLaunchAtLogin;
            if (!launchAtLoginRestored) {
                Log(L"Could not restore launch-at-login after failed configuration apply");
            }
        }

        // Do not unregister a working pair when this transaction only changed
        // an unrelated setting. Reacquiring a global hotkey can itself fail.
        const bool hotkeysRestored = !hotkeysTouched || RegisterConfiguredHotkeys(previous);
        if (hotkeysTouched) hotkeysActive_ = hotkeysRestored;
        if (!hotkeysRestored) {
            Log(L"Could not restore the previous global hotkeys after failed configuration apply");
        }

        config_ = previous;
        committedConfig_ = previous;
        return launchAtLoginRestored && hotkeysRestored;
    };

    const auto rollbackOrNotify = [&]() noexcept {
        if (restorePreviousRuntime()) return;
        trayNotice_ = strings::TrayText(strings::TrayLabel::configRollbackIncomplete, DialogLanguage());
        RefreshTrayPresentation();
    };

    if (hotkeysChanged) {
        if (HotkeysConflict(effectiveCandidate)) {
            Log(L"Rejected configuration: reveal and stow share the same hotkey");
            return SettingsApplyResult::rejectedHotkeyConflict;
        }
        // Register the candidate before touching disk. RegisterHotKey is not
        // transactional, so RegisterConfiguredHotkeys(candidate) removes the
        // old pair and restores neither side on its own; the rollback closure
        // above immediately reinstates the committed pair when staging fails.
        hotkeysTouched = true;
        if (!RegisterConfiguredHotkeys(effectiveCandidate)) {
            hotkeysActive_ = false;
            Log(L"Rejected configuration because the requested global hotkeys could not be registered");
            rollbackOrNotify();
            return SettingsApplyResult::rejectedHotkeyRegistration;
        }
        hotkeysActive_ = true;
    } else if (!hotkeysActive_ && HotkeysRequested(effectiveCandidate)) {
        // The user did not touch the hotkeys, so this is only a retry: another
        // application may have released the combination since it failed at
        // startup. A failed retry is reported, never fatal.
        hotkeysTouched = true;
        if (RegisterConfiguredHotkeys(effectiveCandidate)) {
            hotkeysActive_ = true;
            Log(L"Global hotkeys registered on retry");
        } else {
            hotkeysUnavailable = true;
            Log(L"Global hotkeys remain unavailable; keeping the previous state");
        }
    }

    // Registry state is part of the same logical commit. Verify the resulting
    // state instead of trusting a successful API return alone.
    if (IsLaunchAtLoginEnabled() != desiredLaunchAtLogin) {
        if (!SetLaunchAtLoginEnabled(desiredLaunchAtLogin) ||
            IsLaunchAtLoginEnabled() != desiredLaunchAtLogin) {
            Log(L"Could not stage launch-at-login for configuration apply");
            if (launchAtLoginChanged) {
                // The user asked for this value: refuse the write and restore
                // everything already staged, including the hotkey pair.
                rollbackOrNotify();
                return SettingsApplyResult::rejectedLaunchAtLogin;
            }
            // External drift (another tool or a policy owns the Run entry):
            // the user did not change this switch, so it must not veto the
            // settings that did change. Record what the system actually does
            // instead of the requested value, and leave staged hotkeys alone.
            launchAtLoginUnavailable = true;
            effectiveCandidate.launchAtLogin = IsLaunchAtLoginEnabled();
        } else {
            effectiveCandidate.launchAtLogin = desiredLaunchAtLogin;
        }
    }

    // Write only after every runtime side effect has been staged. If the
    // atomic Save fails, the rollback closure restores both the old registry
    // state and the old hotkeys, so the file never becomes the only new state.
    if (!effectiveCandidate.Save(configPath_)) {
        Log(L"Could not save config; rolling back staged runtime state: %ls",
            configPath_.c_str());
        rollbackOrNotify();
        return SettingsApplyResult::rejectedConfigSave;
    }

    const bool updateFrequencyChanged =
        committedConfig_.updateCheckFrequency != effectiveCandidate.updateCheckFrequency;
    config_ = effectiveCandidate;
    committedConfig_ = effectiveCandidate;
    if (updateFrequencyChanged) {
        Update::SetCheckFrequency(ToUpdateCheckFrequency(config_.updateCheckFrequency));
    }
    trayNotice_.clear();
    windows_.ApplyConfig();
    RefreshTrayPresentation();
    if (hotkeysUnavailable) return SettingsApplyResult::appliedHotkeysUnavailable;
    if (launchAtLoginUnavailable) {
        return SettingsApplyResult::appliedLaunchAtLoginUnavailable;
    }
    return SettingsApplyResult::applied;
}

bool App::AddLastUsableForegroundToManagedApps() {
    const auto remembered = lastUsableForeground_.Target();
    if (!remembered.has_value()) {
        Log(L"Could not add the last foreground application: no usable target");
        return false;
    }

    const HWND target = reinterpret_cast<HWND>(remembered->window);
    const auto identity = CaptureWindowProcessIdentity(target);
    if (!identity.has_value() || identity->processId != remembered->processId ||
        identity->processCreationTime != remembered->processCreationTime ||
        CaptureUsableForeground(target) != remembered) {
        Log(L"Could not add the last foreground application: HWND %p identity changed", target);
        return false;
    }

    if (config_.IsManagedProcessPath(identity->imagePath)) return true;
    AppConfig candidate = config_;
    if (!candidate.AddManagedProcessPath(identity->imagePath)) {
        Log(L"Rejected foreground executable path for HWND %p", target);
        return false;
    }
    return settings_protocol::SettingsApplySucceeded(ApplyConfig(candidate));
}

settings_protocol::StowPreviousForegroundResult App::StowPreviousForeground() {
    using settings_protocol::StowPreviousForegroundResult;
    const auto remembered = lastUsableForeground_.Target();
    if (!remembered.has_value()) {
        // No remembered external foreground window. Guessing here would stow
        // whatever happened to be active - which, with Settings in front, is
        // Ledge's own companion.
        Log(L"Stow previous foreground refused: no remembered usable target");
        return StowPreviousForegroundResult::noUsableTarget;
    }

    const HWND target = reinterpret_cast<HWND>(remembered->window);
    const auto identity = CaptureWindowProcessIdentity(target);
    if (!identity.has_value() || identity->processId != remembered->processId ||
        identity->processCreationTime != remembered->processCreationTime ||
        CaptureUsableForeground(target) != remembered) {
        Log(L"Stow previous foreground refused: HWND %p identity changed", target);
        return StowPreviousForegroundResult::noUsableTarget;
    }

    if (!windows_.StowForeground(target)) {
        Log(L"Stow previous foreground failed for HWND %p", target);
        return StowPreviousForegroundResult::noUsableTarget;
    }
    InvalidateTaskbarTargets();
    RecordTemporaryStowedApps();
    RefreshTrayPresentation();
    Log(L"Stow previous foreground stowed HWND %p", target);
    return StowPreviousForegroundResult::stowed;
}

void App::RecordTemporaryStowedApps() {
    // One scan covers every explicit stow entry point: the tray row, the global
    // stow hotkey, and the companion's stow action all end in the coordinator,
    // and all of them reach here after the session exists.
    std::vector<std::wstring> additions;
    for (const auto& entry : windows_.StowedEntries()) {
        if (!entry.temporary || entry.imagePath.empty()) continue;
        if (config_.IsManagedProcessPath(entry.imagePath)) continue;
        if (config_.IsKnownAppPath(entry.imagePath)) continue;
        additions.push_back(entry.imagePath);
    }
    if (additions.empty()) return;

    AppConfig candidate = config_;
    bool changed = false;
    for (auto& path : additions) changed = candidate.RememberKnownAppPath(path) || changed;
    if (!changed) return;

    // This is a record, not a user setting: it must survive even if the user
    // never applies anything from the companion, because the companion reads
    // the list from disk. A failed write only loses the colour entry point, so
    // it is logged instead of surfaced as a settings failure.
    if (!candidate.Save(configPath_)) {
        Log(L"Could not persist the stowed-application record");
        return;
    }
    config_ = std::move(candidate);
    // This successful disk write also advances the rollback snapshot. Otherwise
    // a later rejected settings change erases an already-persisted app record.
    committedConfig_.knownAppPaths = config_.knownAppPaths;
    Log(L"Recorded %zu stowed application path(s) for per-app indicator colours",
        additions.size());
}

void App::RememberUsableForeground(HWND window) {
    // WinEvent callbacks can arrive after a newer activation. Never let a
    // delayed raw HWND resurrect a destroyed target or replace the live one.
    if (window != GetForegroundWindow()) return;
    const auto candidate = CaptureUsableForeground(window);
    if (window == GetForegroundWindow()) lastUsableForeground_.Remember(candidate);
}

std::optional<core::ForegroundTarget> App::CaptureUsableForeground(
    HWND window, bool allowCompanion) const {
    const auto usable = [this, window, allowCompanion]() {
        // Settings may receive focus back after a menu, but must never be
        // admitted as an external stow/add-application target.
        if (allowCompanion && IsRegisteredSettingsSender(window)) {
            return IsWindowVisible(window) && !IsIconic(window) && IsWindowEnabled(window);
        }
        return !IsOwnWindow(window) && windows_.IsUsableForeground(window);
    };
    const ULONGLONG generation = WindowDestroyGeneration(window);
    if (!usable()) return std::nullopt;

    const auto identity = CaptureWindowProcessIdentity(window);
    if (!identity.has_value() || !usable() ||
        generation != WindowDestroyGeneration(window)) return std::nullopt;

    return core::ForegroundTarget{
        reinterpret_cast<std::uintptr_t>(window), identity->processId,
        identity->processCreationTime, generation};
}

std::optional<core::ForegroundTarget> App::CaptureTrayTakeoverTarget(HWND window) const {
    // Existing sessions belong in the managed section, never the add picker.
    if (windows_.EventToken(window) != 0) return std::nullopt;
    DWORD cloaked = 0;
    if (FAILED(DwmGetWindowAttribute(window, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))) ||
        cloaked != 0) return std::nullopt;
    return CaptureUsableForeground(window);
}

std::vector<App::TrayTakeoverCandidate> App::CaptureTrayTakeoverCandidates() const {
    struct Census {
        const App* app;
        strings::Language language;
        std::vector<TrayTakeoverCandidate> candidates;
    } census{this, DialogLanguage(), {}};
    const BOOL completed = EnumWindows([](HWND window, LPARAM context) -> BOOL {
        auto& state = *reinterpret_cast<Census*>(context);
        // No exceptions may unwind through a Win32 callback.
        try {
            const auto identity = state.app->CaptureTrayTakeoverTarget(window);
            if (!identity.has_value()) return TRUE;
            const auto process = CaptureWindowProcessIdentity(window);
            if (!process.has_value() || process->processId != identity->processId ||
                process->processCreationTime != identity->processCreationTime) return TRUE;
            wchar_t title[256]{};
            GetWindowTextW(window, title, static_cast<int>(std::size(title)));
            std::wstring appName = std::filesystem::path(process->imagePath).stem().wstring();
            if (appName.empty()) appName = strings::TrayText(strings::TrayLabel::unknownApp, state.language);
            std::wstring label = MenuWindowTitle(appName) + L" · " + MenuWindowTitle(
                title[0] ? title : strings::TrayText(strings::TrayLabel::untitledWindow, state.language));
            state.candidates.push_back({*identity, std::move(label)});
        } catch (...) {
            return FALSE;
        }
        return TRUE;
    }, reinterpret_cast<LPARAM>(&census));
    if (!completed) {
        Log(L"Could not enumerate tray takeover candidates: %lu", GetLastError());
        return {};
    }
    std::stable_sort(census.candidates.begin(), census.candidates.end(),
        [](const auto& lhs, const auto& rhs) { return lhs.label < rhs.label; });
    return std::move(census.candidates);
}

ULONGLONG App::NoteWindowDestroyed(HWND window) {
    if (!window) return 0;
    ++nextWindowDestroyGeneration_;
    if (nextWindowDestroyGeneration_ == 0) ++nextWindowDestroyGeneration_;
    windowDestroyGenerations_[window] = nextWindowDestroyGeneration_;
    PruneDestroyGenerations(windowDestroyGenerations_, nextWindowDestroyGeneration_, window);
    // Invalidate in the callback, even if posting the cleanup message fails.
    lastUsableForeground_.ForgetDestroyed(reinterpret_cast<std::uintptr_t>(window));
    return nextWindowDestroyGeneration_;
}

ULONGLONG App::WindowDestroyGeneration(HWND window) const noexcept {
    const auto found = windowDestroyGenerations_.find(window);
    return found == windowDestroyGenerations_.end() ? 0 : found->second;
}

void App::ScheduleTrayReadd() {
    if (!messageWindow_) return;
    trayReaddAttempts_ = 0;
    trayReaddSteadyStateLogged_ = false;
    if (!SetTimer(messageWindow_, kTrayReaddTimerId, kTrayReaddDelaysMs[0], nullptr)) {
        Log(L"SetTimer(tray re-add) failed: %lu", GetLastError());
        trayReaddTimerRegistered_ = false;
        return;
    }
    trayReaddTimerRegistered_ = true;
    Log(L"Scheduled tray re-add retry");
}

void App::RetryTrayReadd() {
    if (!trayReaddTimerRegistered_) return;
    if (tray_.Readd()) {
        CancelTrayReadd();
        RefreshTrayPresentation();
        Log(L"Tray icon re-added after retry");
        return;
    }

    constexpr std::size_t kDelayCount = sizeof(kTrayReaddDelaysMs) /
                                         sizeof(kTrayReaddDelaysMs[0]);
    if (trayReaddAttempts_ < kDelayCount - 1) ++trayReaddAttempts_;
    const std::size_t delayIndex = std::min<std::size_t>(trayReaddAttempts_, kDelayCount - 1);
    if (delayIndex == kDelayCount - 1 && !trayReaddSteadyStateLogged_) {
        Log(L"Tray icon re-add still pending; continuing low-frequency retries");
        trayReaddSteadyStateLogged_ = true;
    }
    if (!SetTimer(messageWindow_, kTrayReaddTimerId,
                  kTrayReaddDelaysMs[delayIndex], nullptr)) {
        Log(L"SetTimer(tray re-add retry) failed: %lu", GetLastError());
        CancelTrayReadd();
    }
}

void App::CancelTrayReadd() {
    if (trayReaddTimerRegistered_ && messageWindow_) {
        KillTimer(messageWindow_, kTrayReaddTimerId);
    }
    trayReaddTimerRegistered_ = false;
    trayReaddSteadyStateLogged_ = false;
    trayReaddAttempts_ = 0;
}

void App::RefreshUpdateShutdownGate() {
    const bool settingsBlocked =
        IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_;
    updateShutdownGateBlocked_ = settingsBlocked;
    Update::SetShutdownAllowed(!maintenanceMode_ && !settingsBlocked);
}

std::optional<DisplayTopology> App::CaptureDisplayTopology() const {
    TopologyCapture capture;
    // Two independent failure signals. The callback sets capture.failed on any
    // per-monitor read failure; EnumDisplayMonitors itself returning FALSE means
    // the walk aborted, so even a non-empty partial list must be rejected rather
    // than accepted as a baseline.
    if (!EnumDisplayMonitors(nullptr, nullptr, &CollectMonitorBoxes,
                             reinterpret_cast<LPARAM>(&capture))) {
        capture.failed = true;
    }
    return AcceptTopologyCapture(std::move(capture));
}

std::optional<bool> App::ProbeDisplayTopologyChanged() {
    const auto captured = CaptureDisplayTopology();
    switch (ApplyTopologyProbe(displayTopology_, displayTopologyValid_, captured)) {
        case TopologyProbeOutcome::readFailed:
            // Keep the retained snapshot: a failed read is not a change and must
            // not consume the next genuine change.
            return std::nullopt;
        case TopologyProbeOutcome::changed:
            return true;
        case TopologyProbeOutcome::unchanged:
            return false;
    }
    return std::nullopt;
}

void App::ScheduleGeometryReconcile() {
    if (!messageWindow_) return;

    const ULONGLONG settleUntil = GetTickCount64() + kGeometrySettlingWindowMs;
    windows_.BeginGeometrySettling(settleUntil);
    // SetTimer replaces the existing timer with the same ID, so repeated
    // display/power notifications naturally extend the quiet period.
    if (!SetTimer(messageWindow_, kGeometrySettleTimerId,
                  kGeometrySettleDelayMs, nullptr)) {
        Log(L"SetTimer(geometry settle) failed: %lu", GetLastError());
        geometrySettleTimerRegistered_ = false;
        windows_.AuditStowedGeometry();
        windows_.RepositionStowed(true);
        windows_.Tick();
        return;
    }
    geometrySettleTimerRegistered_ = true;
}

void App::ReconcileGeometryAfterSettling() {
    if (!geometrySettleTimerRegistered_) return;
    if (messageWindow_) KillTimer(messageWindow_, kGeometrySettleTimerId);
    geometrySettleTimerRegistered_ = false;
    windows_.AuditStowedGeometry();
    windows_.RepositionStowed();
    windows_.Tick();
}

void App::RemoveMoveSequence(HWND window, ULONG_PTR sequence) {
    const auto found = moveSequences_.find(window);
    if (found == moveSequences_.end()) return;

    auto& sequences = found->second;
    sequences.erase(std::remove(sequences.begin(), sequences.end(), sequence),
                    sequences.end());
    if (sequences.empty()) moveSequences_.erase(found);
}

void App::ReconcilePendingMove(const PendingMove& move, const wchar_t* reason) {
    RemoveMoveSequence(move.window, move.sequence);
    moveEventTokens_.erase(move.sequence);
    moveIdentities_.erase(move.sequence);
    moveMouseDrag_.erase(move.sequence);
    if (!windows_.ValidateEventToken(move.window, move.sessionToken,
                                     move.processId, move.processCreationTime,
                                     move.imagePath, move.destroyGeneration)) {
        Log(L"Ignoring %ls move/size reconcile for stale session on HWND %p",
            reason, move.window);
        return;
    }

    Log(L"Reconciling move/size session %llu for HWND %p (%ls)",
        static_cast<unsigned long long>(move.sequence), move.window, reason);
    windows_.HandleMoveSizeEnded(move.window, move.sessionToken,
                                 move.processId, move.processCreationTime,
                                 move.imagePath, move.destroyGeneration);
    RefreshTrayPresentation();
}

void App::RecoverPendingMoves(HWND window, const wchar_t* reason, ULONG_PTR keepSequence) {
    bool recovered = false;
    for (auto it = pendingMoves_.begin(); it != pendingMoves_.end();) {
        if ((window && it->window != window) ||
            (keepSequence != 0 && it->sequence == keepSequence)) {
            ++it;
            continue;
        }

        const PendingMove move = *it;
        it = pendingMoves_.erase(it);
        ReconcilePendingMove(move, reason);
        recovered = true;
    }

    // A start message can be lost after the hook has recorded its sequence.
    // Remove those unbound records at a lifecycle boundary too, but preserve
    // the sequence currently being admitted by a later start message.
    for (auto sequenceIt = moveSequences_.begin(); sequenceIt != moveSequences_.end();) {
        if (window && sequenceIt->first != window) {
            ++sequenceIt;
            continue;
        }
        auto& sequences = sequenceIt->second;
        for (auto sequenceItForWindow = sequences.begin();
             sequenceItForWindow != sequences.end();) {
            if (keepSequence != 0 && *sequenceItForWindow == keepSequence) {
                ++sequenceItForWindow;
                continue;
            }
            const ULONG_PTR sequence = *sequenceItForWindow;
            const bool stillPending = std::any_of(
                pendingMoves_.begin(), pendingMoves_.end(),
                [sequence](const PendingMove& move) { return move.sequence == sequence; });
            if (stillPending) {
                ++sequenceItForWindow;
                continue;
            }
            moveEventTokens_.erase(sequence);
            moveIdentities_.erase(sequence);
            moveMouseDrag_.erase(sequence);
            sequenceItForWindow = sequences.erase(sequenceItForWindow);
            recovered = true;
        }
        if (sequences.empty()) {
            sequenceIt = moveSequences_.erase(sequenceIt);
        } else {
            ++sequenceIt;
        }
    }

    if (recovered) Log(L"Recovered pending move/size bookkeeping (%ls)", reason);
}

void App::RecoverStaleMoveSessions() {
    const ULONGLONG now = GetTickCount64();
    std::vector<PendingMove> stale;
    for (const auto& move : pendingMoves_) {
        const bool targetGone = !IsWindow(move.window);
        const bool targetMinimized = !targetGone && IsIconic(move.window);
        const bool focusMoved = !targetGone && GetForegroundWindow() != move.window;
        const bool mouseReleased = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) == 0;
        const ULONGLONG elapsed = move.startedAt == 0 || now < move.startedAt
            ? 0 : now - move.startedAt;
        const bool softWatchdog = elapsed >= kMoveSizeWatchdogMs &&
            ((move.mouseDrag && mouseReleased) || (!move.mouseDrag && focusMoved));
        const bool hardWatchdog = elapsed >= kMoveSizeHardWatchdogMs;
        if (targetGone || targetMinimized || softWatchdog || hardWatchdog) {
            stale.push_back(move);
        }
    }

    for (const auto& move : stale) {
        const auto pending = std::find_if(
            pendingMoves_.begin(), pendingMoves_.end(),
            [&move](const PendingMove& candidate) {
                return candidate.sequence == move.sequence;
            });
        if (pending == pendingMoves_.end()) continue;

        const wchar_t* reason = !IsWindow(move.window)
            ? L"watchdog: target destroyed"
            : IsIconic(move.window)
                ? L"watchdog: target minimized"
                : L"watchdog";
        const PendingMove recovered = *pending;
        pendingMoves_.erase(pending);
        ReconcilePendingMove(recovered, reason);
    }
}

bool App::OpenSettings() {
    if (embeddedMode_) {
        const bool accepted = RequestEmbeddedSettings();
        settingsRequestAccepted_ = accepted;
        return accepted;
    }
    // LedgeNative.exe is a maintenance-only compatibility helper. It must
    // never launch a second resident or a legacy WinUI companion process.
    return false;
}

settings_protocol::SettingsApplyResult App::ApplySettingsPayload(const std::wstring& payload) {
    using namespace ledge::settings_protocol;
    if (payload == kResetCommand) {
        AppConfig candidate = config_;
        candidate.ResetInteraction();
        return ApplyConfig(candidate);
    }
    if (payload.rfind(kApplyPrefix, 0) != 0) {
        return SettingsApplyResult::rejectedMalformedPayload;
    }

    AppConfig candidate = config_;
    if (!candidate.LoadSerialized(payload)) {
        Log(L"Rejected malformed WinUI settings payload");
        return SettingsApplyResult::rejectedMalformedPayload;
    }

    return ApplyConfig(candidate);
}

LRESULT CALLBACK App::MessageWindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    auto* self = reinterpret_cast<App*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto* create = reinterpret_cast<CREATESTRUCTW*>(lParam);
        self = static_cast<App*>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    if (!self) return DefWindowProcW(window, message, wParam, lParam);
    const LRESULT result = self->HandleMessage(window, message, wParam, lParam);
    // Hotkeys, taskbar commits and move events must accelerate the first frame,
    // rather than waiting for the previous idle interval to expire.
    if (self->timerRegistered_ && self->messageWindow_ == window) self->UpdateTimerCadence();
    return result;
}

LRESULT App::HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    if (taskbarHookBridge_.HandleMessage(message, wParam, lParam)) return 0;
    // Restore can enter synchronous Win32 dispatch. Do not admit timer, tray,
    // settings-open or reveal work while its final safety decision is pending.
    if (maintenanceMode_ && message != WM_COPYDATA) {
        return DefWindowProcW(window, message, wParam, lParam);
    }
    if (settingsRequestMessage_ != 0 && message == settingsRequestMessage_) {
        // A second `LedgeNative.exe --settings` is a request to the resident
        // instance, not a reason to create a second settings process.
        OpenSettings();
        // This acknowledgement means the request was accepted or a settings
        // window is already visible. It is intentionally separate from
        // OpenSettings()'s Boolean, which reports foreground ownership.
        return settingsRequestAccepted_ ? 1 : 0;
    }

    // Lifecycle state is owned by this message-loop thread. The exported API
    // only posts or synchronously sends these messages.
    if (embeddedMode_ && message == embeddedStopMessage_) {
        embeddedStopRequested_ = true;
        embeddedStopPending_.store(true, std::memory_order_release);
        if (IsEmbeddedSettingsOpen()) RequestEmbeddedSettingsClose();
        else {
            embeddedSettingsLaunchPending_ = false;
            PostQuitMessage(EXIT_SUCCESS);
        }
        return 0;
    }
    if (embeddedMode_ && message == embeddedSettingsMessage_) {
        if (embeddedStopPending_.load(std::memory_order_acquire) ||
            !Update::TryBeginSettingsLaunch()) {
            settingsRequestAccepted_ = false;
            EmitEmbeddedEvent(5, "settings request rejected during update or shutdown handoff");
            return 0;
        }
        settingsRequestAccepted_ = true;
        embeddedSettingsLaunchPending_ = true;
        updateShutdownGateBlocked_ = true;
        EmitEmbeddedEvent(1, "settings requested");
        return 0;
    }
    if (embeddedMode_ && message == embeddedRegisterSettingsMessage_) {
        const HWND settingsWindow = reinterpret_cast<HWND>(wParam);
        const DWORD processId = static_cast<DWORD>(lParam);
        DWORD actualProcessId = 0;
        if (embeddedStopPending_.load(std::memory_order_acquire) ||
            !settingsWindow || processId == 0 || processId != GetCurrentProcessId() ||
            !IsWindow(settingsWindow) || GetWindow(settingsWindow, GW_OWNER) != nullptr ||
            GetParent(settingsWindow) != nullptr || !IsWindowEnabled(settingsWindow) ||
            reinterpret_cast<ULONG_PTR>(GetPropW(settingsWindow, kSettingsWindowPropertyName)) !=
                kSettingsWindowPropertyMarker ||
            GetWindowThreadProcessId(settingsWindow, &actualProcessId) == 0 ||
            actualProcessId != processId) return 0;
        if (embeddedSettingsWindow_ &&
            (embeddedSettingsWindow_ != settingsWindow ||
             embeddedSettingsProcessId_ != processId)) return 0;
        embeddedSettingsWindow_ = settingsWindow;
        embeddedSettingsProcessId_ = processId;
        embeddedSettingsOpen_.store(true, std::memory_order_release);
        embeddedSettingsLaunchPending_ = false;
        embeddedCloseRequestSent_ = false;
        RefreshUpdateShutdownGate();
        EmitEmbeddedEvent(2, "settings window registered");
        return 1;
    }
    if (embeddedMode_ && message == embeddedUnregisterSettingsMessage_) {
        const HWND settingsWindow = reinterpret_cast<HWND>(wParam);
        const DWORD processId = static_cast<DWORD>(lParam);
        if (settingsWindow == embeddedSettingsWindow_ &&
            processId == embeddedSettingsProcessId_) {
            ClearEmbeddedSettingsWindow("settings window unregistered");
            return 1;
        }
        return 0;
    }

    if (taskbarCreatedMessage_ != 0 && message == taskbarCreatedMessage_) {
        RefreshTaskbarHook(true);
        InvalidateTaskbarTargets();
        taskbarCache_.Invalidate();
        Log(L"TaskbarCreated received; re-adding tray icon");
        if (!tray_.Readd()) {
            Log(L"Tray icon could not be re-added after TaskbarCreated");
            ScheduleTrayReadd();
        } else {
            CancelTrayReadd();
            RefreshTrayPresentation();
        }
        return 0;
    }

    if (message == WM_SETTINGCHANGE) {
        const auto* section = reinterpret_cast<const wchar_t*>(lParam);
        if (section == nullptr || _wcsicmp(section, L"ImmersiveColorSet") == 0) {
            InvalidateSystemDarkAppearanceCache();
        }
    }

    switch (message) {
        case WM_HOTKEY:
            if (revealHotkeyRegistered_ && wParam == kRevealHotkeyId) {
                windows_.RevealNext();
                InvalidateTaskbarTargets();
            } else if (stowHotkeyRegistered_ && wParam == kStowHotkeyId) {
                const HWND foreground = GetForegroundWindow();
                if (!IsOwnWindow(foreground)) {
                    // The companion is Ledge's own window, so a stow hotkey
                    // pressed while Settings is in front does nothing rather
                    // than dragging the settings surface off screen. Sessions
                    // created here are explicit and temporary: record the app
                    // so the companion can still offer it a colour.
                    const std::wstring elevatedNotice = strings::TrayText(
                        strings::TrayLabel::elevatedWindowNotStowed, DialogLanguage());
                    if (windows_.StowForeground(foreground)) {
                        InvalidateTaskbarTargets();
                        RecordTemporaryStowedApps();
                        if (trayNotice_ == elevatedNotice) trayNotice_.clear();
                    } else if (RunsAboveOurIntegrity(foreground)) {
                        // Otherwise the hotkey looks dead: say why in the tray and beep.
                        Log(L"Stow hotkey refused for elevated window %p", foreground);
                        trayNotice_ = elevatedNotice;
                        MessageBeep(MB_ICONWARNING);
                    }
                }
            }
            RefreshTrayPresentation();
            return 0;
        case WM_TIMER:
            if (wParam == kWindowTimerId) {
                RefreshTaskbarHook();
                if (embeddedMode_ && embeddedSettingsWindow_ &&
                    !IsRegisteredSettingsSender(embeddedSettingsWindow_)) {
                    ClearEmbeddedSettingsWindow("settings window disappeared");
                }
                if (updateShutdownGateBlocked_) RefreshUpdateShutdownGate();
                RecoverStaleMoveSessions();
                windows_.Tick();
                RefreshTaskbarTargets();
                UpdateTaskbarScanDemand();
            } else if (wParam == kTrayReaddTimerId) {
                RetryTrayReadd();
            } else if (wParam == kGeometrySettleTimerId) {
                ReconcileGeometryAfterSettling();
            } else if (wParam == kTaskbarClickRetryTimerId) {
                KillTimer(messageWindow_, kTaskbarClickRetryTimerId);
                taskbarClickRetryTimerRegistered_ = false;
                DispatchTaskbarClick(taskbarClick_.sequence);
            }
            return 0;
        case kTaskbarClickMessage:
            DispatchTaskbarClick(static_cast<ULONG_PTR>(wParam));
            return 0;
        case kTaskbarReplayMessage:
            if (taskbarClick_.hit && taskbarClick_.sequence == static_cast<ULONG_PTR>(wParam)) {
                ReplayTaskbarClick(taskbarClick_.downPoint, taskbarClick_.point);
            }
            return 0;
        case kTaskbarDiagnosticMessage:
            // Formatted here, never in the input hook: the hook only records.
            LogTaskbarDiagnostic();
            return 0;
        case kApplicationActivityRefreshMessage:
            // Clear before sampling so a lifecycle event that arrives during
            // this pass can enqueue the next reconciliation instead of being
            // lost behind the coalescing flag.
            InterlockedExchange(&applicationActivityRefreshPending_, FALSE);
            if (const HWND foreground = GetForegroundWindow();
                foreground && !IsOwnWindow(foreground)) {
                windows_.HandleForeground(foreground, false);
            }
            windows_.Tick();
            return 0;
        case kForegroundChangedMessage:
            {
                const HWND foreground = reinterpret_cast<HWND>(wParam);
                if (foreground == GetForegroundWindow() &&
                    windows_.ValidateEventToken(foreground,
                                                static_cast<ULONG_PTR>(lParam)) &&
                    foreground == GetForegroundWindow()) {
                    // Neither Alt-Tab key timing nor grouped-taskbar activation
                    // identifies a selected HWND. Until an exact selection source
                    // exists these remain fail-closed (normal shell input passes
                    // through), while iconic rescue still runs in the controller.
                    windows_.HandleForeground(foreground, false);
                    RefreshTrayPresentation();
                } else {
                    Log(L"Ignoring stale foreground event for HWND %p", foreground);
                }
            }
            return 0;
        case kDestroyMessage:
            {
                const HWND destroyedWindow = reinterpret_cast<HWND>(wParam);
                const ULONG_PTR destroyedSessionToken = static_cast<ULONG_PTR>(lParam);
                ULONGLONG destroyedGeneration = 0;
                if (auto generation = destroyEventGenerations_.find(destroyedWindow);
                    generation != destroyEventGenerations_.end() &&
                    !generation->second.empty()) {
                    destroyedGeneration = generation->second.front();
                    generation->second.pop_front();
                    if (generation->second.empty()) {
                        destroyEventGenerations_.erase(generation);
                    }
                }

                // OBJECT_DESTROY is posted asynchronously. The same HWND can
                // be reused before this message is handled, so the handle and
                // event token are not enough to identify the old session. A
                // move admitted after the destroy event carries the new
                // generation and must survive this cleanup.
                const auto generationMatches = [destroyedGeneration](ULONGLONG generation) {
                    return destroyedGeneration == 0 || generation == 0 ||
                           generation < destroyedGeneration;
                };
                const auto sequenceGeneration = [this](ULONG_PTR sequence) {
                    const auto pending = std::find_if(
                        pendingMoves_.begin(), pendingMoves_.end(),
                        [sequence](const PendingMove& move) {
                            return move.sequence == sequence;
                        });
                    if (pending != pendingMoves_.end()) return pending->destroyGeneration;
                    const auto identity = moveIdentities_.find(sequence);
                    return identity == moveIdentities_.end()
                        ? 0ULL : identity->second.destroyGeneration;
                };
                const auto matchesDestroyedSession = [this, destroyedSessionToken,
                                                        &generationMatches,
                                                        &sequenceGeneration](ULONG_PTR sequence) {
                    const auto token = moveEventTokens_.find(sequence);
                    const ULONG_PTR sequenceToken = token == moveEventTokens_.end() ? 0 : token->second;
                    return sequenceToken == destroyedSessionToken &&
                           generationMatches(sequenceGeneration(sequence));
                };

                std::vector<PendingMove> destroyedMoves;
                for (auto pending = pendingMoves_.begin(); pending != pendingMoves_.end();) {
                    if (pending->window != destroyedWindow ||
                        !matchesDestroyedSession(pending->sequence)) {
                        ++pending;
                        continue;
                    }
                    destroyedMoves.push_back(*pending);
                    pending = pendingMoves_.erase(pending);
                }
                for (const auto& move : destroyedMoves) {
                    ReconcilePendingMove(move, L"window destroy");
                }

                const auto moveSequence = moveSequences_.find(destroyedWindow);
                if (moveSequence != moveSequences_.end()) {
                    auto& sequences = moveSequence->second;
                    for (auto sequence = sequences.begin(); sequence != sequences.end();) {
                        if (!matchesDestroyedSession(*sequence)) {
                            ++sequence;
                            continue;
                        }
                        const ULONG_PTR value = *sequence;
                        moveEventTokens_.erase(value);
                        moveIdentities_.erase(value);
                        moveMouseDrag_.erase(value);
                        sequence = sequences.erase(sequence);
                    }
                    if (sequences.empty()) moveSequences_.erase(moveSequence);
                }
                for (auto token = moveEventTokens_.begin(); token != moveEventTokens_.end();) {
                    const bool stillQueued = std::any_of(
                        pendingMoves_.begin(), pendingMoves_.end(),
                        [sequence = token->first](const PendingMove& move) {
                            return move.sequence == sequence;
                        });
                    const bool stillTracked = std::any_of(
                        moveSequences_.begin(), moveSequences_.end(),
                        [sequence = token->first](const auto& item) {
                            return std::find(item.second.begin(), item.second.end(), sequence) !=
                                   item.second.end();
                        });
                    if (matchesDestroyedSession(token->first) && !stillQueued && !stillTracked) {
                        moveMouseDrag_.erase(token->first);
                        moveIdentities_.erase(token->first);
                        token = moveEventTokens_.erase(token);
                    } else {
                        ++token;
                    }
                }
                windows_.HandleDestroyed(destroyedWindow, destroyedSessionToken,
                                          destroyedGeneration);
                RefreshTrayPresentation();
            }
            return 0;
        case kMoveSizeEndedMessage:
            {
                const HWND movedWindow = reinterpret_cast<HWND>(wParam);
                const ULONG_PTR sequence = static_cast<ULONG_PTR>(lParam);
                const auto pending = std::find_if(
                    pendingMoves_.begin(), pendingMoves_.end(),
                    [movedWindow, sequence](const PendingMove& move) {
                        return move.window == movedWindow && move.sequence == sequence;
                    });
                if (pending != pendingMoves_.end()) {
                    const PendingMove move = *pending;
                    pendingMoves_.erase(pending);
                    ReconcilePendingMove(move, L"EVENT_SYSTEM_MOVESIZEEND");
                } else {
                    RemoveMoveSequence(movedWindow, sequence);
                    moveEventTokens_.erase(sequence);
                    moveIdentities_.erase(sequence);
                    moveMouseDrag_.erase(sequence);
                }
            }
            return 0;
        case kMoveSizeStartedMessage:
            if (lParam != 0) {
                const HWND movingWindow = reinterpret_cast<HWND>(wParam);
                const ULONG_PTR sequence = static_cast<ULONG_PTR>(lParam);
                RecoverPendingMoves(movingWindow, L"new move/size start", sequence);
                const auto token = moveEventTokens_.find(sequence);
                const ULONG_PTR eventToken = token == moveEventTokens_.end() ? 0 : token->second;
                const auto mouseDrag = moveMouseDrag_.find(sequence);
                const bool isMouseDrag = mouseDrag == moveMouseDrag_.end()
                    ? ((GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0)
                    : mouseDrag->second;
                MoveIdentity identity{};
                if (const auto found = moveIdentities_.find(sequence);
                    found != moveIdentities_.end()) {
                    identity = std::move(found->second);
                    moveIdentities_.erase(found);
                }
                pendingMoves_.push_back({movingWindow, sequence, eventToken,
                                         GetTickCount64(), isMouseDrag,
                                         identity.processId,
                                         identity.processCreationTime,
                                         std::move(identity.imagePath),
                                         identity.destroyGeneration});
                windows_.HandleMoveSizeStarted(movingWindow, eventToken,
                                                pendingMoves_.back().mouseDrag,
                                                pendingMoves_.back().processId,
                                                pendingMoves_.back().processCreationTime,
                                                pendingMoves_.back().imagePath,
                                                pendingMoves_.back().destroyGeneration);
            }
            return 0;
        case kMoveSizeBoundaryMessage:
            if (lParam == kMoveBoundaryMinimize) {
                RecoverPendingMoves(reinterpret_cast<HWND>(wParam),
                                    L"minimize boundary");
            } else {
                RecoverPendingMoves(nullptr,
                                    lParam == kMoveBoundaryDesktopSwitch
                                        ? L"desktop/session boundary"
                                        : L"move/size lifecycle boundary");
            }
            return 0;
        case kTrayMessage:
            HandleTrayCallback(wParam, lParam);
            return 0;
        case WM_COPYDATA: {
            const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lParam);
            if (data && data->dwData == maintenance::kRequestCopyDataId) {
                return static_cast<LRESULT>(HandleMaintenanceRequest(wParam, data));
            }
            if (maintenanceMode_ || !data || data->dwData != ledge::settings_protocol::kCopyDataId ||
                !IsRegisteredSettingsSender(reinterpret_cast<HWND>(wParam)) ||
                !ledge::settings_protocol::IsPayloadWellFormed(data)) {
                return FALSE;
            }
            const auto* text = static_cast<const wchar_t*>(data->lpData);
            const std::size_t length = data->cbData / sizeof(wchar_t);
            std::wstring payload(text, text + length);
            while (!payload.empty() && payload.back() == L'\0') payload.pop_back();
            if (payload == ledge::settings_protocol::kApplyStatusCommand) {
                // The reason channel for a refused write. It carries a value
                // only after a settings command, and 0 means "nothing
                // recorded", so an older companion never sees a new shape.
                return static_cast<LRESULT>(lastApplyResult_);
            }
            if (payload == ledge::settings_protocol::kAddForegroundManagedAppCommand) {
                // Not a settings transaction: it must not erase the reason the
                // previous write was refused.
                return AddLastUsableForegroundToManagedApps() ? TRUE : FALSE;
            }
            if (payload == ledge::settings_protocol::kStowPreviousForegroundCommand) {
                // Like the add-foreground command, this is an action rather
                // than a settings transaction: it must not erase the reason the
                // previous write was refused. The reply is a small enum instead
                // of a Boolean so a companion can tell "this native build does
                // not have the command" (0) from "there was nothing to stow".
                return static_cast<LRESULT>(StowPreviousForeground());
            }
            lastApplyResult_ = ApplySettingsPayload(payload);
            return ledge::settings_protocol::SettingsApplySucceeded(lastApplyResult_)
                ? TRUE : FALSE;
        }
        case WM_DISPLAYCHANGE:
        case WM_SETTINGCHANGE:
        case WM_DPICHANGED:
            {
                bool topologyChanged = false;
                if (message == WM_SETTINGCHANGE) {
                    // WM_SETTINGCHANGE is a catch-all broadcast: theme, locale
                    // and environment changes send it too, and its lParam is not
                    // a documented parameter discriminator. Only a real change
                    // in the monitor/work-area layout may count as a boundary.
                    const auto probed = ProbeDisplayTopologyChanged();
                    if (!probed.has_value()) return 0;
                    topologyChanged = *probed;
                } else if (auto refreshed = CaptureDisplayTopology()) {
                    // Authoritative display/DPI message: keep the existing
                    // unconditional recovery path, and refresh the snapshot so a
                    // later WM_SETTINGCHANGE diff starts from the new layout.
                    displayTopology_ = std::move(*refreshed);
                    displayTopologyValid_ = true;
                }
                if (!IsDisplayBoundary(message, topologyChanged,
                                       WM_DISPLAYCHANGE, WM_DPICHANGED)) {
                    return 0;
                }
            }
            InvalidateTaskbarTargets();
            taskbarCache_.Invalidate();
            RecoverPendingMoves(nullptr, L"display boundary");
            ScheduleGeometryReconcile();
            return 0;
        case WM_QUERYENDSESSION:
            RecoverPendingMoves(nullptr, L"session shutdown boundary");
            return TRUE;
        case WM_ENDSESSION:
            if (wParam != FALSE) {
                // The session really is ending. Returning without quitting let
                // Windows kill the process after its grace period, which
                // skipped the restore Shutdown() performs and left stowed
                // windows at their parked position.
                RecoverPendingMoves(nullptr, L"session end boundary");
                PostQuitMessage(0);
            }
            return 0;
        case WM_WTSSESSION_CHANGE:
            InvalidateTaskbarTargets();
            taskbarCache_.Invalidate();
            RecoverPendingMoves(nullptr, L"remote session boundary");
            return 0;
        case WM_POWERBROADCAST:
            InvalidateTaskbarTargets();
            taskbarCache_.Invalidate();
            if (wParam == PBT_APMRESUMEAUTOMATIC ||
                wParam == PBT_APMRESUMECRITICAL ||
                wParam == PBT_APMRESUMESUSPEND ||
                wParam == PBT_APMRESUMESTANDBY) {
                RecoverPendingMoves(nullptr, L"power resume boundary");
                // Coalesce the burst of resume/display/DPI notifications.
                // The controller suppresses external-intent decisions during
                // the settling window, then audits before rehoming.
                ScheduleGeometryReconcile();
            }
            return TRUE;
        case Update::kShutdownRequestMessage: {
            // WinSparkle has already launched the installer. Only the native
            // message-loop thread may begin shutdown, so the callback above
            // posts here instead of touching window state from its worker.
            RefreshUpdateShutdownGate();
            const bool handoffApproved = Update::ShutdownHandoffApproved();
            if (!maintenanceMode_ && (handoffApproved || !updateShutdownGateBlocked_)) {
                // The installer must not induce a process exit until every
                // stable snapped/expanded session has a durable handoff. The
                // coordinator writes this before Shutdown() visibly returns
                // all old-process windows to their normal frames.
                if (!windows_.PrepareUpdateHandoff()) {
                    Log(L"Blocked WinSparkle shutdown request: update layout handoff could not be committed");
                    Update::SetShutdownAllowed(false);
                    return 0;
                }
                Log(L"Accepted WinSparkle shutdown request on the native message loop after layout handoff");
                PostQuitMessage(0);
            } else {
                Log(L"Blocked WinSparkle shutdown request: Settings companion or maintenance mode is active");
            }
            return 0;
        }
        case kExitMessage:
            if (Update::ShutdownHandoffApproved()) {
                Log(L"Ignored manual exit while WinSparkle owns the shutdown handoff");
            } else if (embeddedMode_ && (IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_)) {
                embeddedStopRequested_ = true;
                if (IsEmbeddedSettingsOpen()) {
                    RequestEmbeddedSettingsClose();
                } else {
                    embeddedSettingsLaunchPending_ = false;
                    RefreshUpdateShutdownGate();
                    PostQuitMessage(EXIT_SUCCESS);
                }
            } else {
                PostQuitMessage(0);
            }
            return 0;
        default:
            return DefWindowProcW(window, message, wParam, lParam);
    }
}

bool App::ForwardSettingsRequestToExistingInstance() {
    if (settingsRequestMessage_ == 0) return false;

    // The resident creates its mutex before the hidden message window. A
    // second `--settings` process can therefore observe the mutex first and
    // race the resident's window creation. Retry the exact class/title pair
    // for a short bounded interval instead of showing a false "already
    // running" failure to the user.
    constexpr int kAttempts = 20;
    constexpr DWORD kRetryDelayMs = 50;
    for (int attempt = 0; attempt < kAttempts; ++attempt) {
        const HWND resident = FindWindowW(kMessageClass, L"LedgeNative");
        if (resident && resident != messageWindow_) {
            DWORD_PTR result = 0;
            const LRESULT delivered = SendMessageTimeoutW(
                resident,
                settingsRequestMessage_,
                0,
                0,
                SMTO_ABORTIFHUNG | SMTO_BLOCK,
                2000,
                &result);
            if (delivered != 0 && result != 0) {
                Log(L"Forwarded --settings to the resident LedgeNative instance");
                return true;
            }
            Log(L"Resident LedgeNative rejected --settings request (attempt %d): %lu",
                attempt + 1, delivered == 0 ? GetLastError() : ERROR_INVALID_FUNCTION);
            return false;
        }
        if (attempt + 1 < kAttempts) Sleep(kRetryDelayMs);
    }

    Log(L"Could not find the resident LedgeNative message window for --settings");
    return false;
}

void App::ToggleForeground(HWND foreground) {
    if (IsOwnWindow(foreground)) {
        // The tray row is disabled for Ledge's own windows; this guard is the
        // second half of the same rule (Settings and the indicator never
        // become a stow target).
        Log(L"Foreground toggle ignored because Ledge owns the foreground window");
        return;
    }
    windows_.ToggleForeground(foreground);
    InvalidateTaskbarTargets();
    RecordTemporaryStowedApps();
}

void App::HandleTrayCallback(WPARAM iconOrCoordinates, LPARAM callback) {
    // NOTIFYICON_VERSION_4 packs the event in LOWORD(lParam) and the icon ID
    // in HIWORD(lParam); older shells put the icon ID in wParam and the event
    // directly in lParam. Keep both layouts working for remote sessions and
    // older notification-area hosts.
    const DWORD_PTR payload = static_cast<DWORD_PTR>(callback);
    const bool version4 = tray_.UsesVersion4Callbacks();
    const UINT eventCode = version4 ? LOWORD(payload) : static_cast<UINT>(payload);
    const UINT iconId = version4 ? HIWORD(payload) : static_cast<UINT>(iconOrCoordinates);
    Log(L"Tray callback event %u icon %u", eventCode, iconId);
    if (iconId != Tray::kIconId) {
        Log(L"Ignoring tray callback for unexpected icon id %u", iconId);
        return;
    }

    std::optional<POINT> callbackAnchor;
    bool keyboardContextInvocation = false;
    if (version4 && (eventCode == kTrayCallbackRightButtonUp ||
                     eventCode == WM_CONTEXTMENU)) {
        const POINT candidate{
            static_cast<LONG>(static_cast<SHORT>(LOWORD(iconOrCoordinates))),
            static_cast<LONG>(static_cast<SHORT>(HIWORD(iconOrCoordinates)))};
        if (candidate.x != -1 || candidate.y != -1) {
            callbackAnchor = candidate;
        } else if (eventCode == WM_CONTEXTMENU) {
            // (-1, -1) is the shell's keyboard-invocation sentinel. Anchor
            // this path to the real notification icon rather than whichever
            // window happens to own the cursor at the time.
            keyboardContextInvocation = true;
        }
    }

    switch (eventCode) {
        case kTrayCallbackRightButtonUp:
        case WM_CONTEXTMENU:
            ShowTrayMenu(keyboardContextInvocation, callbackAnchor);
            return;
        case NIN_KEYSELECT:
            ShowTrayMenu(true);
            return;
        case WM_LBUTTONUP:
        case NIN_SELECT:
            // Left click opens the flyout on the first click, like the macOS
            // status-item popover; right click and keyboard keep the menu.
            if (trayFlyoutDismissedAt_ != 0 &&
                GetTickCount64() - trayFlyoutDismissedAt_ < kTrayFlyoutReopenGuardMs) {
                trayFlyoutDismissedAt_ = 0;
                return;
            }
            ShowTrayMenu(false, std::nullopt, true);
            return;
        default:
            return;
    }
}

void App::ShowTrayMenu(bool keyboardAnchor, std::optional<POINT> callbackAnchor, bool flyout) {
    if (trayMenuOpen_) {
        Log(L"Ignoring nested tray-menu request");
        return;
    }
    trayMenuOpen_ = true;

    // Capture this before TrackPopupMenu activates the hidden message host.
    // The command remains available from the menu even though a tray click now
    // follows the macOS status-item convention and opens the menu first.
    const HWND menuForeground = GetForegroundWindow();
    RememberUsableForeground(menuForeground);
    const auto trayTarget = lastUsableForeground_;
    const auto trayForegroundIdentity = trayTarget.Target();
    HWND trayForeground = trayForegroundIdentity.has_value()
        ? reinterpret_cast<HWND>(trayForegroundIdentity->window) : nullptr;
    if (!trayTarget.Matches(CaptureUsableForeground(trayForeground))) {
        trayForeground = nullptr;
    }
    // Action and focus-return targets differ when Settings owned the
    // foreground: cancelling its menu must not activate the cached app.
    auto menuReturnIdentity = CaptureUsableForeground(menuForeground, true);
    if (!menuReturnIdentity.has_value() && trayForeground) {
        menuReturnIdentity = trayForegroundIdentity;
    }
    const auto restoreMenuForeground = [&]() {
        if (!menuReturnIdentity.has_value()) return false;
        const HWND returnWindow = reinterpret_cast<HWND>(menuReturnIdentity->window);

        if (CaptureUsableForeground(returnWindow, true) != menuReturnIdentity) {
            Log(L"Skipped tray foreground restore for stale HWND %p", returnWindow);
            return false;
        }
        if (!SetForegroundWindow(returnWindow) || GetForegroundWindow() != returnWindow) {
            Log(L"SetForegroundWindow(tray restore) failed or was denied for %p: %lu",
                returnWindow, GetLastError());
            return false;
        }
        return true;
    };
    POINT point{};
    RECT trayRect{};
    const bool haveTrayAnchor = keyboardAnchor && tray_.GetRect(trayRect);
    if (callbackAnchor) {
        point = *callbackAnchor;
    } else if (haveTrayAnchor) {
        point.x = trayRect.left + (trayRect.right - trayRect.left) / 2;
        point.y = trayRect.bottom;
    } else if (!GetCursorPos(&point)) {
        Log(L"GetCursorPos(tray menu) failed: %lu", GetLastError());
        point = {0, 0};
    }
    tray_.SuppressTooltip();
    HMENU menu = CreatePopupMenu();
    if (!menu) {
        Log(L"CreatePopupMenu failed: %lu", GetLastError());
        tray_.RestoreTooltip();
        trayMenuOpen_ = false;
        return;
    }
    std::vector<TrayTarget> trayTargets;
    std::vector<HMENU> windowMenus;
    const auto language = DialogLanguage();
    const auto tr = [language](strings::TrayLabel label) { return strings::TrayText(label, language); };

    std::wstring trayStatus = L"Ledge Windows";
    if (!hotkeysActive_) trayStatus += std::wstring(L" · ") + tr(strings::TrayLabel::shortcutsUnavailable);
    if (!trayNotice_.empty()) trayStatus += L" · " + trayNotice_;
    AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, trayStatus.c_str());
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);

    // Capture once for this menu. Indices must not be rebound after its modal loop.
    const auto takeoverCandidates = CaptureTrayTakeoverCandidates();
    AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, tr(strings::TrayLabel::takeOverWindow));
    for (std::size_t index = 0; index < takeoverCandidates.size(); ++index) {
        const std::wstring label = std::to_wstring(index + 1) + L". " +
                                  takeoverCandidates[index].label;
        AppendMenuW(menu, MF_STRING,
                    kFirstWindowTakeoverCommand + static_cast<UINT>(index), label.c_str());
    }
    if (takeoverCandidates.empty()) {
        AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0,
                    tr(strings::TrayLabel::noTakeoverCandidates));
    }
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);

    const auto stowedEntries = windows_.StowedEntries();
    if (!stowedEntries.empty()) {
        const std::wstring status = std::wstring(tr(strings::TrayLabel::stowedWindows)) + L" · " +
            std::to_wstring(stowedEntries.size());
        AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, status.c_str());
        for (std::size_t index = 0; index < stowedEntries.size(); ++index) {
            const auto& entry = stowedEntries[index];
            std::wstring label = entry.title.empty()
                ? std::wstring(tr(strings::TrayLabel::untitledWindow))
                : MenuWindowTitle(entry.title);
            label = std::to_wstring(index + 1) + L". " + label;
            trayTargets.push_back({entry.target, entry.sessionToken});

            HMENU windowMenu = CreatePopupMenu();
            if (!windowMenu) {
                Log(L"CreatePopupMenu(window %zu) failed: %lu", index, GetLastError());
                UINT fallbackFlags = MF_STRING;
                if (entry.isExpanded) fallbackFlags |= MF_CHECKED;
                AppendMenuW(menu, fallbackFlags,
                            kFirstWindowToggleCommand + static_cast<UINT>(index),
                            label.c_str());
                continue;
            }
            const UINT toggleCommand =
                kFirstWindowToggleCommand + static_cast<UINT>(index);
            const UINT pinCommand = kFirstWindowPinCommand + static_cast<UINT>(index);
            const UINT restoreCommand =
                kFirstWindowRestoreCommand + static_cast<UINT>(index);
            const wchar_t* toggleTitle = entry.isExpanded
                ? (entry.isPinned ? tr(strings::TrayLabel::collapseAndUnpin)
                                  : tr(strings::TrayLabel::collapse))
                : tr(strings::TrayLabel::callBack);
            AppendMenuW(windowMenu, MF_STRING, toggleCommand, toggleTitle);

            UINT pinFlags = MF_STRING;
            if (!entry.isExpanded) pinFlags |= MF_DISABLED | MF_GRAYED;
            if (entry.isPinned) pinFlags |= MF_CHECKED;
            AppendMenuW(windowMenu, pinFlags, pinCommand, tr(strings::TrayLabel::keepOpen));
            AppendMenuW(windowMenu, MF_SEPARATOR, 0, nullptr);
            AppendMenuW(windowMenu, MF_STRING, restoreCommand, tr(strings::TrayLabel::putBackAndStop));

            windowMenus.resize(index + 1, nullptr);
            windowMenus[index] = windowMenu;
            UINT windowFlags = MF_STRING | MF_POPUP;
            if (entry.isExpanded) windowFlags |= MF_CHECKED;
            AppendMenuW(menu, windowFlags, reinterpret_cast<UINT_PTR>(windowMenu),
                        label.c_str());
        }
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, kRestoreAllCommand, tr(strings::TrayLabel::putEverythingBack));
    }

    const auto current = std::find_if(
        stowedEntries.begin(), stowedEntries.end(), [trayForeground](const WindowCoordinator::StowedEntry& entry) {
            return entry.target == trayForeground;
        });
    const bool hasUsableForeground =
        trayForeground && IsWindow(trayForeground) && trayForeground != messageWindow_ &&
        !IsOwnWindow(trayForeground);
    std::wstring currentLabel = tr(strings::TrayLabel::stowCurrent);
    if (current != stowedEntries.end()) {
        currentLabel = current->isExpanded ?
            (current->isPinned ? tr(strings::TrayLabel::collapseCurrentAndUnpin)
                               : tr(strings::TrayLabel::collapseCurrent)) :
            tr(strings::TrayLabel::callBackCurrent);
    }
    if (hasUsableForeground) {
        wchar_t title[160]{};
        const int length = GetWindowTextW(trayForeground, title,
                                          static_cast<int>(sizeof(title) / sizeof(title[0])));
        if (length > 0) {
            std::wstring foregroundTitle = MenuWindowTitle(
                std::wstring(title, static_cast<std::size_t>(length)));
            currentLabel += L" · " + foregroundTitle;
        }
    }

    if (!stowedEntries.empty()) AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    const UINT currentFlags = hasUsableForeground
        ? MF_STRING : MF_STRING | MF_DISABLED | MF_GRAYED;
    AppendMenuW(menu, currentFlags, kToggleCurrentCommand, currentLabel.c_str());
    AppendMenuW(menu, MF_STRING, kSettingsCommand, tr(strings::TrayLabel::settings));
    // The update channel is only compiled into release builds. When it is not
    // baked in, keep an honest disabled row (like the settings page labels the
    // platform boundary) rather than a dead entry that would fail silently.
    if (Update::Available()) {
        AppendMenuW(menu, MF_STRING, kCheckUpdatesCommand, tr(strings::TrayLabel::checkForUpdates));
    } else {
        AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0,
                    tr(strings::TrayLabel::updatesUnavailable));
    }
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kExitCommand, tr(strings::TrayLabel::quit));

    UINT command = 0;
    bool presented = false;
    if (flyout) {
        // Same rows and command ids as the menu above (the per-window
        // submenus are reused for the row "more" button), so the dispatch
        // below is shared. The flyout is modal like TrackPopupMenu.
        TrayFlyoutModel model;
        std::wstring headline = L"Ledge Windows";
        if (!stowedEntries.empty()) {
            headline = std::wstring(tr(strings::TrayLabel::stowedWindows)) + L" · " +
                std::to_wstring(stowedEntries.size());
        }
        model.headline = headline;
        if (!hotkeysActive_) model.detail = tr(strings::TrayLabel::shortcutsUnavailable);
        if (!trayNotice_.empty()) {
            if (!model.detail.empty()) model.detail += L" · ";
            model.detail += trayNotice_;
        }
        model.emptyTitle = tr(strings::TrayLabel::noStowedWindows);
        model.emptyHint = tr(strings::TrayLabel::emptyStowHint);
        std::vector<HICON> rowIcons;
        for (std::size_t index = 0; index < stowedEntries.size(); ++index) {
            const auto& entry = stowedEntries[index];
            SHFILEINFOW fileInfo{};
            HICON icon = nullptr;
            if (!entry.imagePath.empty() &&
                SHGetFileInfoW(entry.imagePath.c_str(), 0, &fileInfo, sizeof(fileInfo),
                               SHGFI_ICON | SHGFI_SMALLICON) != 0) {
                icon = fileInfo.hIcon;
            }
            rowIcons.push_back(icon);
            TrayFlyoutRow row;
            row.title = entry.title.empty() ? std::wstring(tr(strings::TrayLabel::untitledWindow))
                                            : MenuWindowTitle(entry.title);
            row.icon = icon;
            row.expanded = entry.isExpanded;
            row.toggleCommand = kFirstWindowToggleCommand + static_cast<UINT>(index);
            // Short verb like the macOS popover row; the command is the same
            // toggle (collapse-and-unpin when pinned), the menu keeps the
            // long wording and the "more" submenu shows the pin state.
            row.toggleLabel = entry.isExpanded ? tr(strings::TrayLabel::collapse)
                                               : tr(strings::TrayLabel::callBack);
            row.moreMenu = index < windowMenus.size() ? windowMenus[index] : nullptr;
            model.rows.push_back(std::move(row));
        }
        if (!stowedEntries.empty()) {
            model.actions.push_back({tr(strings::TrayLabel::putEverythingBack), kRestoreAllCommand});
        }
        // The takeover picker opens as a submenu so the flyout height does not
        // grow with the number of open windows; ids match the menu above.
        HMENU takeoverMenu = CreatePopupMenu();
        if (takeoverMenu) {
            for (std::size_t index = 0; index < takeoverCandidates.size(); ++index) {
                const std::wstring label = std::to_wstring(index + 1) + L". " +
                                          takeoverCandidates[index].label;
                AppendMenuW(takeoverMenu, MF_STRING,
                            kFirstWindowTakeoverCommand + static_cast<UINT>(index), label.c_str());
            }
            if (takeoverCandidates.empty()) {
                AppendMenuW(takeoverMenu, MF_STRING | MF_DISABLED | MF_GRAYED, 0,
                            tr(strings::TrayLabel::noTakeoverCandidates));
            }
        } else {
            Log(L"CreatePopupMenu(takeover) failed: %lu", GetLastError());
        }
        model.actions.push_back({std::wstring(tr(strings::TrayLabel::takeOverWindow)) + L"…", 0,
                                 takeoverMenu != nullptr, false, takeoverMenu});
        model.actions.push_back({currentLabel, kToggleCurrentCommand, hasUsableForeground});
        model.actions.push_back({tr(strings::TrayLabel::settings), kSettingsCommand});
        model.actions.push_back(Update::Available()
            ? TrayFlyoutAction{tr(strings::TrayLabel::checkForUpdates), kCheckUpdatesCommand}
            : TrayFlyoutAction{tr(strings::TrayLabel::updatesUnavailable), 0, false});
        model.actions.push_back({tr(strings::TrayLabel::quit), kExitCommand, true, true});

        POINT anchor = point;
        RECT iconRect{};
        if (tray_.GetRect(iconRect)) {
            anchor = {iconRect.left + (iconRect.right - iconRect.left) / 2,
                      iconRect.top + (iconRect.bottom - iconRect.top) / 2};
        }
        const auto result = TrayFlyout::Run(instance_, messageWindow_, model, anchor);
        for (HICON icon : rowIcons) {
            if (icon != nullptr) DestroyIcon(icon);
        }
        if (takeoverMenu) DestroyMenu(takeoverMenu);
        if (result.failedToActivate) {
            Log(L"Tray flyout could not take the foreground; falling back to the menu");
        } else {
            presented = true;
            command = result.command;
            trayFlyoutDismissedAt_ = result.dismissedByDeactivation ? GetTickCount64() : 0;
            Log(L"Tray flyout returned command %u", command);
        }
    }
    if (!presented) {
        if (!SetForegroundWindow(messageWindow_)) {
            Log(L"SetForegroundWindow(tray menu) failed: %lu", GetLastError());
        }
        UINT menuFlags = TPM_RIGHTBUTTON | TPM_RETURNCMD;
        if (haveTrayAnchor) menuFlags |= TPM_BOTTOMALIGN;
        MatchMenusToAppTheme();
        command = TrackPopupMenu(menu, menuFlags,
                                 point.x, point.y, 0, messageWindow_, nullptr);
        Log(L"Tray menu returned command %u", command);
    }
    tray_.RestoreTooltip();
    DestroyMenu(menu);
    PostMessageW(messageWindow_, WM_NULL, 0, 0);
    // TrackPopupMenu temporarily makes the hidden message host the active
    // owner. Keep the captured target untouched until the selected command has
    // had a chance to take ownership of the foreground window.
    bool commandTookForegroundOwnership = false;
    bool foregroundRestored = false;
    if (command >= kFirstWindowTakeoverCommand &&
        command - kFirstWindowTakeoverCommand < takeoverCandidates.size()) {
        const auto& candidate = takeoverCandidates[command - kFirstWindowTakeoverCommand];
        const HWND target = reinterpret_cast<HWND>(candidate.identity.window);
        if (CaptureTrayTakeoverTarget(target) != candidate.identity) {
            trayNotice_ = tr(strings::TrayLabel::takeoverTargetChanged);
            Log(L"Ignored stale tray takeover target %p", target);
        } else if (windows_.StowForeground(target)) {
            InvalidateTaskbarTargets();
            RecordTemporaryStowedApps();
            trayNotice_.clear();
            commandTookForegroundOwnership = GetForegroundWindow() != messageWindow_;
        } else {
            trayNotice_ = tr(strings::TrayLabel::takeoverFailed);
        }
    } else if (command == kToggleCurrentCommand) {
        if (current != stowedEntries.end()) {
            if (current->isExpanded) {
                const bool collapsed =
                    windows_.CollapseWindow(current->target, current->sessionToken);
                commandTookForegroundOwnership = collapsed &&
                    GetForegroundWindow() != messageWindow_;
                if (collapsed) InvalidateTaskbarTargets();
            } else {
                const bool toggled =
                    windows_.ToggleWindow(current->target, current->sessionToken);
                commandTookForegroundOwnership = toggled &&
                    GetForegroundWindow() != messageWindow_;
                if (toggled) InvalidateTaskbarTargets();
            }
        } else if (trayForegroundIdentity.has_value()) {
            // TrackPopupMenu is synchronous: while it is open, a user can
            // close the original window and Windows may reuse its HWND/PID.
            // Re-capture identity immediately before acting on this raw HWND.
            if (CaptureUsableForeground(trayForeground) == trayForegroundIdentity) {
                ToggleForeground(trayForeground);
                commandTookForegroundOwnership = GetForegroundWindow() != messageWindow_;
            } else {
                Log(L"Ignored stale tray foreground target");
            }
        }
    } else if (command == kRestoreAllCommand) {
        const bool restored = windows_.RestoreAll();
        InvalidateTaskbarTargets();
        commandTookForegroundOwnership = restored && GetForegroundWindow() != messageWindow_;
        if (restored) trayNotice_.clear();
        else trayNotice_ = strings::TrayText(strings::TrayLabel::windowsStillNotRestored, DialogLanguage());
    } else if (command == kExitCommand) {
        // An update installer may already have won the shutdown race. Let the
        // dedicated update message perform the handoff instead of allowing a
        // manual exit to bypass durable layout capture.
        if (Update::ShutdownHandoffApproved()) {
            Log(L"Ignored manual exit while WinSparkle owns the shutdown handoff");
        } else {
            // Posting quit does not transfer focus. Repair the hidden menu host
            // before shutdown, including when there are no managed windows.
            if (embeddedMode_ && (IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_)) {
                embeddedStopRequested_ = true;
                if (IsEmbeddedSettingsOpen()) {
                    RequestEmbeddedSettingsClose();
                } else {
                    embeddedSettingsLaunchPending_ = false;
                    RefreshUpdateShutdownGate();
                    PostQuitMessage(EXIT_SUCCESS);
                }
            } else {
                PostQuitMessage(0);
            }
        }
    } else if (command == kSettingsCommand) {
        commandTookForegroundOwnership = OpenSettings();
    } else if (command == kCheckUpdatesCommand) {
        Update::CheckWithUI();
    } else if (command >= kFirstWindowToggleCommand &&
               command - kFirstWindowToggleCommand < trayTargets.size()) {
        const auto& target = trayTargets[command - kFirstWindowToggleCommand];
        const auto& entry = stowedEntries[command - kFirstWindowToggleCommand];
        if (entry.isExpanded) {
            const bool collapsed =
                windows_.CollapseWindow(target.window, target.sessionToken);
            commandTookForegroundOwnership = collapsed &&
                GetForegroundWindow() != messageWindow_;
            if (collapsed) InvalidateTaskbarTargets();
        } else {
            const bool toggled =
                windows_.ToggleWindow(target.window, target.sessionToken);
            commandTookForegroundOwnership = toggled &&
                GetForegroundWindow() != messageWindow_;
            if (toggled) InvalidateTaskbarTargets();
        }
    } else if (command >= kFirstWindowPinCommand &&
               command - kFirstWindowPinCommand < trayTargets.size()) {
        const auto& target = trayTargets[command - kFirstWindowPinCommand];
        windows_.TogglePinnedWindow(target.window, target.sessionToken);
    } else if (command >= kFirstWindowRestoreCommand &&
               command - kFirstWindowRestoreCommand < trayTargets.size()) {
        const auto& target = trayTargets[command - kFirstWindowRestoreCommand];
        if (windows_.RestoreWindow(target.window, target.sessionToken)) {
            InvalidateTaskbarTargets();
            trayNotice_.clear();
        } else trayNotice_ = strings::TrayText(strings::TrayLabel::windowNotRestored, DialogLanguage());
    }
    if (!commandTookForegroundOwnership && GetForegroundWindow() == messageWindow_) {
        // Commands that successfully reveal, restore, or open Settings have
        // their own focus handoff. Only repair the owner focus if that handoff
        // did not happen.
        foregroundRestored = restoreMenuForeground();
    }
    if (!commandTookForegroundOwnership && !foregroundRestored &&
        (!GetForegroundWindow() || GetForegroundWindow() == messageWindow_)) {
        // NIM_SETFOCUS is intentionally last. Calling it before the command
        // and foreground restoration changes the active window to Explorer's
        // notification area and makes the identity-checked restore above
        // impossible for otherwise harmless menu actions.
        tray_.SetFocus();
    }
    RefreshTrayPresentation();
    trayMenuOpen_ = false;
}

void App::RefreshTrayPresentation() {
    std::wstring tooltip = L"Ledge Windows";
    if (!trayNotice_.empty()) tooltip += L" · " + trayNotice_;
    const auto entries = windows_.StowedEntries();
    const auto language = DialogLanguage();
    if (!entries.empty()) {
        tooltip += std::wstring(L" · ") + strings::TrayText(strings::TrayLabel::stowedWindows, language) +
            L" " + std::to_wstring(entries.size());
    }
    if (!hotkeysActive_) {
        tooltip += std::wstring(L" · ") + strings::TrayText(strings::TrayLabel::shortcutsUnavailable, language);
    }
    tray_.SetTooltip(tooltip);
}

strings::Language App::DialogLanguage() const noexcept {
    const bool systemChinese = PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_CHINESE;
    return strings::ResolveLanguage(config_.language, configLoaded_, systemChinese);
}

void App::ShowStartupFailure(const wchar_t* stage) {
    if (startupFailureShown_) return;
    startupFailureShown_ = true;
    const auto language = DialogLanguage();
    const auto dialog = strings::DialogText(strings::Dialog::startupFailed, language);
    const auto message = strings::StartupFailureMessage(language, stage ? stage : L"", startupFailureDetail_);
    MessageBoxW(nullptr, message.c_str(), dialog.title, MB_OK | MB_ICONERROR | MB_TOPMOST);
}

bool App::IsOwnWindow(HWND window) const {
    if (!window) return true;
    // The in-process WinUI settings window is part of Ledge too. Treating it
    // as external would let foreground actions target the settings surface.
    return windows_.IsOwnWindow(window, messageWindow_) ||
           IsRegisteredSettingsSender(window);
}

void App::QueueApplicationActivityRefresh() noexcept {
    if (!messageWindow_) return;
    if (InterlockedCompareExchange(&applicationActivityRefreshPending_, TRUE, FALSE) != FALSE) {
        return;
    }
    if (!PostMessageW(messageWindow_, kApplicationActivityRefreshMessage, 0, 0)) {
        // Allow a later lifecycle event to retry. The periodic controller tick
        // remains the fallback when the queue is unavailable during shutdown.
        InterlockedExchange(&applicationActivityRefreshPending_, FALSE);
    }
}

void CALLBACK App::WinEventProc(HWINEVENTHOOK /*hook*/, DWORD event, HWND window, LONG objectId,
                                LONG /*childId*/, DWORD /*eventThread*/, DWORD /*eventTime*/) {
    if (!g_app) return;
    if (event == EVENT_OBJECT_DESTROY && objectId == OBJID_WINDOW) {
        // Record the destruction before posting to the message host. This is
        // also the generation guard for a raw foreground HWND captured before
        // TrackPopupMenu enters its modal loop: a later HWND reuse in the same
        // process must not be treated as the menu's original target.
        const ULONGLONG generation = g_app->NoteWindowDestroyed(window);
        const ULONG_PTR token = g_app->windows_.DestroyEventToken(window);
        g_app->destroyEventGenerations_[window].push_back(generation);
        if (g_app->messageWindow_ &&
            !PostMessageW(g_app->messageWindow_, kDestroyMessage,
                          reinterpret_cast<WPARAM>(window), static_cast<LPARAM>(token))) {
            auto queued = g_app->destroyEventGenerations_.find(window);
            if (queued != g_app->destroyEventGenerations_.end()) {
                auto& generations = queued->second;
                const auto exact = std::find(generations.begin(), generations.end(), generation);
                if (exact != generations.end()) generations.erase(exact);
                if (generations.empty()) g_app->destroyEventGenerations_.erase(queued);
            }
            Log(L"PostMessageW(window destroy) failed: %lu", GetLastError());
        }
    } else if ((event >= EVENT_SYSTEM_MENUSTART && event <= EVENT_SYSTEM_MENUPOPUPEND) ||
               (event >= EVENT_SYSTEM_CAPTURESTART && event <= EVENT_SYSTEM_CAPTUREEND) ||
               (event >= EVENT_SYSTEM_DIALOGSTART && event <= EVENT_SYSTEM_DIALOGEND)) {
        // Do not inspect foreign HWNDs or manipulate controllers in a WinEvent
        // callback. One coalesced app-thread pass re-samples the authoritative
        // state, while the normal timer remains the missed-event fallback.
        g_app->QueueApplicationActivityRefresh();
    } else if (event == EVENT_SYSTEM_FOREGROUND && window && !g_app->IsOwnWindow(window)) {
        // Capture before the extra posted-message hop; a later destroy must
        // invalidate this snapshot, not be undone by that queued message.
        g_app->RememberUsableForeground(window);
        const ULONG_PTR token = g_app->windows_.EventToken(window);
        if (g_app->messageWindow_) {
            if (!PostMessageW(g_app->messageWindow_, kForegroundChangedMessage,
                              reinterpret_cast<WPARAM>(window), static_cast<LPARAM>(token))) {
                Log(L"PostMessageW(foreground) failed: %lu", GetLastError());
            }
        }
        Log(L"Foreground changed to %p", window);
    } else if (event == EVENT_SYSTEM_MOVESIZESTART && window && !g_app->IsOwnWindow(window)) {
        ULONG_PTR sequence = ++g_app->nextMoveSequence_;
        if (sequence == 0) sequence = ++g_app->nextMoveSequence_;
        g_app->moveSequences_[window].push_back(sequence);
        g_app->moveEventTokens_[sequence] = g_app->windows_.EventToken(window);
        const auto identity = CaptureWindowProcessIdentity(window);
        g_app->moveIdentities_[sequence] = App::MoveIdentity{
            identity.has_value() ? identity->processId : 0,
            identity.has_value() ? identity->processCreationTime : 0,
            identity.has_value() ? identity->imagePath : std::wstring{},
            g_app->WindowDestroyGeneration(window),
        };
        g_app->moveMouseDrag_[sequence] =
            (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
        if (g_app->messageWindow_ &&
            !PostMessageW(g_app->messageWindow_, kMoveSizeStartedMessage,
                          reinterpret_cast<WPARAM>(window), static_cast<LPARAM>(sequence))) {
            auto pending = g_app->moveSequences_.find(window);
            if (pending != g_app->moveSequences_.end()) {
                pending->second.pop_back();
                if (pending->second.empty()) g_app->moveSequences_.erase(pending);
            }
            g_app->moveEventTokens_.erase(sequence);
            g_app->moveIdentities_.erase(sequence);
            g_app->moveMouseDrag_.erase(sequence);
            Log(L"PostMessageW(move/size start) failed: %lu", GetLastError());
        }
    } else if (event == EVENT_SYSTEM_MOVESIZEEND && window && !g_app->IsOwnWindow(window)) {
        const auto pending = g_app->moveSequences_.find(window);
        if (pending == g_app->moveSequences_.end() || pending->second.empty()) return;
        const ULONG_PTR moveSequence = pending->second.front();
        if (g_app->messageWindow_ &&
            !PostMessageW(g_app->messageWindow_, kMoveSizeEndedMessage,
                          reinterpret_cast<WPARAM>(window),
                          static_cast<LPARAM>(moveSequence))) {
            Log(L"PostMessageW(move/size end) failed: %lu", GetLastError());
            return;
        }
        pending->second.pop_front();
        if (pending->second.empty()) g_app->moveSequences_.erase(pending);
    } else if (event == EVENT_SYSTEM_MINIMIZESTART && window &&
               !g_app->IsOwnWindow(window)) {
        if (g_app->messageWindow_ &&
            !PostMessageW(g_app->messageWindow_, kMoveSizeBoundaryMessage,
                          reinterpret_cast<WPARAM>(window), kMoveBoundaryMinimize)) {
            Log(L"PostMessageW(minimize boundary) failed: %lu", GetLastError());
        }
    } else if (event == EVENT_SYSTEM_DESKTOPSWITCH) {
        g_app->InvalidateTaskbarTargets();
        g_app->taskbarCache_.Invalidate();
        if (g_app->messageWindow_ &&
            !PostMessageW(g_app->messageWindow_, kMoveSizeBoundaryMessage, 0,
                          kMoveBoundaryDesktopSwitch)) {
            Log(L"PostMessageW(desktop boundary) failed: %lu", GetLastError());
        }
    }
}

}

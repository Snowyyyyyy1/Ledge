#pragma once

#include <windows.h>

#include <atomic>
#include <deque>
#include <filesystem>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

#include "AppConfig.h"
#include "DisplayBoundary.h"
#include "NativeStrings.h"
#include "SettingsProtocol.h"
#include "Tray.h"
#include "TaskbarIntent.h"
#include "TaskbarHookBridge.h"
#include "WindowCoordinator.h"
#include "ledge/foreground_target.hpp"

namespace ledge::native {

class App final {
public:
    App();
    int Run(HINSTANCE instance, int showCommand, PWSTR commandLine);

    struct EmbeddedCallbacks {
        void (*onEvent)(void* userData, unsigned eventCode, const char* messageUtf8);
        void* userData;
    };
    int RunEmbedded(const std::filesystem::path& configPath, EmbeddedCallbacks callbacks,
                    HINSTANCE moduleInstance);
    bool RequestEmbeddedStop() noexcept;
    bool RequestEmbeddedSettings() noexcept;
    bool IsEmbeddedSettingsOpen() const noexcept;
    HWND EmbeddedMessageWindow() const noexcept;
    bool RegisterEmbeddedSettingsWindow(HWND hwnd, DWORD processId) noexcept;
    bool UnregisterEmbeddedSettingsWindow(HWND hwnd, DWORD processId) noexcept;

private:
    struct PendingMove;

    static LRESULT CALLBACK MessageWindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam);
    static LRESULT CALLBACK MouseInputProc(int code, WPARAM message, LPARAM data);
    static taskbarhook::ipc::Decision CommitTaskbarHookClick(
        const taskbarhook::ipc::ClickData& click, void* context) noexcept;
    static LRESULT CALLBACK KeyboardInputProc(int code, WPARAM message, LPARAM data);
    static void CALLBACK TaskbarCensusEventProc(HWINEVENTHOOK, DWORD event, HWND window,
                                               LONG objectId, LONG childId, DWORD, DWORD);
    void RefreshTaskbarTargets();
    void RefreshTaskbarHook(bool force = false) noexcept;
    bool UpdateTimerCadence() noexcept;
    // Reads the current monitor/work-area layout. Returns std::nullopt when the
    // read failed or produced no monitors, so callers can keep the previous
    // snapshot instead of treating a failed read as a change.
    std::optional<DisplayTopology> CaptureDisplayTopology() const;
    // Diffs a fresh read against the retained snapshot. std::nullopt means the
    // read failed (keep the old snapshot, no boundary); otherwise true when the
    // layout changed and false when it is identical.
    std::optional<bool> ProbeDisplayTopologyChanged();
    // True while the pointer sits in a taskbar band (see RefreshTaskbarTargets).
    bool PointerInTaskbarBand(LONG margin) const;
    void UpdateTaskbarScanDemand() noexcept;
    void DispatchTaskbarClick(ULONG_PTR sequence);
    void ReplayTaskbarClick(POINT downPoint, POINT upPoint) noexcept;
    void ClearTaskbarIntent() noexcept;
    void InvalidateTaskbarTargets(bool preserveCompletedClick = false) noexcept;
    bool HandleTaskbarMouse(WPARAM message, const MSLLHOOKSTRUCT& input) noexcept;
    // A taskbar click Ledge did not claim must explain itself on the next run.
    // The record is filled inside the low-level hook (no I/O, no allocation)
    // and the message loop formats it, so the input path stays untouched.
    enum class TaskbarStage { declined, armed, injected, applied, replayed };
    struct TaskbarDiagnostic {
        TaskbarStage stage = TaskbarStage::declined;
        taskbar::Hit hit;
        taskbar::MatchKind kind = taskbar::MatchKind::NoMatch;
        core::TaskbarToggleAction action = core::TaskbarToggleAction::none;
        HWND target = nullptr;
        ULONG_PTR session = 0;
        bool snapshotFresh = false;
        bool hitFound = false;
        // Negative means "no snapshot at all"; the click path rejects a stale
        // census before it ever looks at the button cache, so the age is the
        // first thing to read when a click was not claimed.
        long long snapshotAgeMs = -1;
        bool censusRunning = false;
        // Why a claim was abandoned after the gesture had already been
        // swallowed: the click itself cannot show which revalidation failed.
        const wchar_t* reason = L"";
        POINT point{};
    };
    // Resolve the cached decision for `point` and record it. Returns false
    // without recording when the point is not inside an observed taskbar, so
    // ordinary desktop clicks never produce a log line. Hook-safe.
    bool RecordTaskbarClick(TaskbarStage stage, POINT point) noexcept;
    void RecordTaskbarOutcome(TaskbarStage stage, POINT point, const taskbar::Hit& hit,
                              taskbar::MatchKind kind, core::TaskbarToggleAction action,
                              HWND target, ULONG_PTR session, bool snapshotFresh = true,
                              bool hitFound = true, long long snapshotAgeMs = -1,
                              bool censusRunning = false, const wchar_t* reason = L"") noexcept;
    // Keep the details of the click Ledge swallowed and then handed back.
    void MarkTaskbarReplayed(POINT point) noexcept;
    void LogTaskbarDiagnostic();
    std::vector<taskbar::ManagedTarget> CaptureTaskbarTargets(bool& complete) const;
    static void CALLBACK WinEventProc(HWINEVENTHOOK hook, DWORD event, HWND window, LONG objectId,
                                      LONG childId, DWORD eventThread, DWORD eventTime);
    void QueueApplicationActivityRefresh() noexcept;
    LRESULT HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam);
    int RunMaintenance(const std::wstring& expectedRoot);
    maintenance::Reply HandleMaintenanceRequest(WPARAM senderProcessId,
                                                 const COPYDATASTRUCT* data);
    bool Initialize(HINSTANCE instance);
    bool Shutdown();
    void HandleTrayCallback(WPARAM iconId, LPARAM event);
    void ToggleForeground(HWND foreground);
    bool OpenSettings();
    void EmitEmbeddedEvent(unsigned eventCode, const char* messageUtf8) noexcept;
    bool IsRegisteredSettingsSender(HWND window) const noexcept;
    void RequestEmbeddedSettingsClose() noexcept;
    void ClearEmbeddedSettingsWindow(const char* reason) noexcept;
    settings_protocol::SettingsApplyResult ApplySettingsPayload(const std::wstring& payload);
    bool AddLastUsableForegroundToManagedApps();
    // Stows the window that was frontmost before Ledge took the foreground
    // (Settings opening, or the tray menu). Shares the tray row and the global
    // stow hotkey target rule exactly: the last remembered non-Ledge
    // foreground window, revalidated by identity, and no action at all when
    // that target is missing or has changed.
    settings_protocol::StowPreviousForegroundResult StowPreviousForeground();
    // Persists the executable path of every window that is currently stowed
    // as an explicit temporary session, so the settings companion can offer a
    // colour override for an application it would otherwise see no reason to
    // list. Never touches managedProcessPaths.
    void RecordTemporaryStowedApps();
    settings_protocol::SettingsApplyResult ApplyConfig(const AppConfig& candidate);
    void RememberUsableForeground(HWND window);
    std::optional<core::ForegroundTarget> CaptureUsableForeground(
        HWND window, bool allowCompanion = false) const;
    struct TrayTakeoverCandidate {
        core::ForegroundTarget identity;
        std::wstring label;
    };
    std::optional<core::ForegroundTarget> CaptureTrayTakeoverTarget(HWND window) const;
    std::vector<TrayTakeoverCandidate> CaptureTrayTakeoverCandidates() const;
    ULONGLONG NoteWindowDestroyed(HWND window);
    ULONGLONG WindowDestroyGeneration(HWND window) const noexcept;
    bool RegisterConfiguredHotkeys();
    bool RegisterConfiguredHotkeys(const AppConfig& candidate);
    void UnregisterConfiguredHotkeys();
    void ShowTrayMenu(bool keyboardAnchor = false,
                      std::optional<POINT> callbackAnchor = std::nullopt,
                      bool flyout = false);
    void RefreshUpdateShutdownGate();
    void RemoveMoveSequence(HWND window, ULONG_PTR sequence);
    void ReconcilePendingMove(const PendingMove& move, const wchar_t* reason);
    void RecoverPendingMoves(HWND window, const wchar_t* reason,
                             ULONG_PTR keepSequence = 0);
    void RecoverStaleMoveSessions();
    void RefreshTrayPresentation();
    void ScheduleTrayReadd();
    void RetryTrayReadd();
    void CancelTrayReadd();
    void ScheduleGeometryReconcile();
    void ReconcileGeometryAfterSettling();
    void ShowStartupFailure(const wchar_t* stage);
    strings::Language DialogLanguage() const noexcept;
    bool ForwardSettingsRequestToExistingInstance();
    bool IsOwnWindow(HWND window) const;

    struct PendingMove {
        HWND window = nullptr;
        ULONG_PTR sequence = 0;
        ULONG_PTR sessionToken = 0;
        ULONGLONG startedAt = 0;
        bool mouseDrag = false;
        DWORD processId = 0;
        ULONGLONG processCreationTime = 0;
        std::wstring imagePath;
        ULONGLONG destroyGeneration = 0;
    };

    struct MoveIdentity {
        DWORD processId = 0;
        ULONGLONG processCreationTime = 0;
        std::wstring imagePath;
        ULONGLONG destroyGeneration = 0;
    };

    struct TrayTarget {
        HWND window = nullptr;
        ULONG_PTR sessionToken = 0;
    };

    HINSTANCE instance_ = nullptr;
    HANDLE instanceMutex_ = nullptr;
    HWND messageWindow_ = nullptr;
    taskbar::Cache taskbarCache_;
    TaskbarHookBridge taskbarHookBridge_;
    bool taskbarHookStarted_ = false;
    core::TaskbarToggleIntent taskbarToggleIntent_;
    HHOOK mouseInputHook_ = nullptr;
    HHOOK keyboardInputHook_ = nullptr;
    HWINEVENTHOOK taskbarCensusHook_ = nullptr;
    HWINEVENTHOOK taskbarCensusNameHook_ = nullptr;
    struct TaskbarTargets {
        std::vector<taskbar::ManagedTarget> windows;
        ULONGLONG observedAt = 0;
        HWND foreground = nullptr;
    };
    std::shared_ptr<const TaskbarTargets> taskbarTargets_;
    struct TaskbarClick {
        taskbar::Hit hit;
        std::shared_ptr<const TaskbarTargets> targets;
        POINT downPoint{};
        POINT point{};
        HWND target = nullptr;
        HWND foreground = nullptr;
        ULONG_PTR session = 0;
        ULONG_PTR sequence = 0;
        ULONGLONG at = 0;
        unsigned retryCount = 0;
        // Kept so a failed revalidation can report what it was about to do.
        core::TaskbarToggleAction action = core::TaskbarToggleAction::none;
    } taskbarClick_;
    TaskbarDiagnostic taskbarDiagnostic_;
    ULONG_PTR taskbarInputSequence_ = 0;
    ULONGLONG taskbarCensusGeneration_ = 0;
    // A completed census is reusable until it ages out or a known boundary
    // changes. The timer still observes the pointer cheaply, but it must not
    // repeat the full top-level-window walk while this generation is clean.
    ULONGLONG taskbarObservedGeneration_ = 0;
    std::uint64_t taskbarObservedStateFingerprint_ = 0;
    bool taskbarStateFingerprintInitialized_ = false;
    ULONGLONG taskbarCensusLogAt_ = 0;
    ULONGLONG censusMetricsLogAt_ = 0;
    ULONGLONG censusSamples_ = 0;
    ULONGLONG censusTotalMs_ = 0;
    ULONGLONG censusMaxMs_ = 0;
    bool taskbarTargetsDirty_ = true;
    bool taskbarPointerInBand_ = false;
    ULONGLONG taskbarScanLingerUntil_ = 0;
    // The first abandoned census is logged, later ones are throttled: a
    // publisher that never succeeds is invisible from the click alone.
    bool taskbarCensusLogged_ = false;
    ULONGLONG taskbarRefreshAt_ = 0;
    bool taskbarRefreshing_ = false;
    bool taskbarSwallowUp_ = false;
    bool taskbarClickRetryTimerRegistered_ = false;
    taskbar::RotationCursor taskbarToggleCursor_;
    bool taskbarComInitialized_ = false;
    unsigned int taskbarModifiers_ = 0;
    HWINEVENTHOOK foregroundHook_ = nullptr;
    HWINEVENTHOOK menuLifecycleHook_ = nullptr;
    HWINEVENTHOOK dialogLifecycleHook_ = nullptr;
    HWINEVENTHOOK captureLifecycleHook_ = nullptr;
    HWINEVENTHOOK destroyHook_ = nullptr;
    HWINEVENTHOOK moveSizeStartHook_ = nullptr;
    HWINEVENTHOOK moveSizeHook_ = nullptr;
    HWINEVENTHOOK minimizeStartHook_ = nullptr;
    HWINEVENTHOOK desktopSwitchHook_ = nullptr;
    // Menu/dialog/capture hooks are only wake-up signals. Coalesce their
    // callbacks before the UI thread asks WindowCoordinator to resample the
    // current foreground/GUI-thread evidence.
    volatile LONG applicationActivityRefreshPending_ = FALSE;
    HMODULE wtsApi_ = nullptr;
    bool sessionNotificationsRegistered_ = false;
    std::deque<PendingMove> pendingMoves_;
    ULONG_PTR nextMoveSequence_ = 0;
    std::unordered_map<HWND, std::deque<ULONG_PTR>> moveSequences_;
    std::unordered_map<ULONG_PTR, ULONG_PTR> moveEventTokens_;
    std::unordered_map<ULONG_PTR, MoveIdentity> moveIdentities_;
    std::unordered_map<HWND, std::deque<ULONGLONG>> destroyEventGenerations_;
    // WinEvent callbacks run before the message-window callback. Capture the
    // input modality at the source event so a very fast mouse drag cannot be
    // misclassified after the button has already been released.
    std::unordered_map<ULONG_PTR, bool> moveMouseDrag_;
    bool revealHotkeyRegistered_ = false;
    bool stowHotkeyRegistered_ = false;
    bool timerRegistered_ = false;
    unsigned windowTimerIntervalMs_ = 0;
    bool timerResolutionRaised_ = false;
    bool trayReaddTimerRegistered_ = false;
    bool geometrySettleTimerRegistered_ = false;
    // Retained monitor/work-area/effective-DPI layout. Seeded at startup;
    // WM_SETTINGCHANGE is only a boundary when a fresh read differs.
    DisplayTopology displayTopology_;
    bool displayTopologyValid_ = false;
    bool trayReaddSteadyStateLogged_ = false;
    unsigned int trayReaddAttempts_ = 0;
    bool duplicateInstance_ = false;
    bool duplicateRequestDelivered_ = false;
    bool settingsRequested_ = false;
    // The HKCU Run entry this app writes starts it with --background; that
    // launch must never raise a modal box when another instance is running.
    bool backgroundRequested_ = false;
    std::wstring startupFailureDetail_;
    bool settingsRequestAccepted_ = false;
    bool maintenanceMode_ = false;
    bool configLoaded_ = false;
    bool updateShutdownGateBlocked_ = false;
    bool hotkeysActive_ = true;
    // What the most recent settings command did, for kApplyStatusCommand.
    settings_protocol::SettingsApplyResult lastApplyResult_ =
        settings_protocol::SettingsApplyResult::none;
    bool startupFailureShown_ = false;
    bool trayMenuOpen_ = false;
    ULONGLONG trayFlyoutDismissedAt_ = 0;
    UINT taskbarCreatedMessage_ = 0;
    UINT settingsRequestMessage_ = 0;
    core::ForegroundTargetCache lastUsableForeground_;
    ULONGLONG nextWindowDestroyGeneration_ = 0;
    std::unordered_map<HWND, ULONGLONG> windowDestroyGenerations_;
    std::wstring trayNotice_;
    AppConfig config_;
    AppConfig committedConfig_;
    std::filesystem::path configPath_;
    WindowCoordinator windows_;
    Tray tray_;
    EmbeddedCallbacks embeddedCallbacks_{};
    std::atomic<bool> embeddedReady_{false};
    std::atomic<bool> embeddedSettingsOpen_{false};
    // Set before posting the stop message so concurrent UI calls cannot admit
    // a new Settings request or registration after shutdown has begun.
    std::atomic<bool> embeddedStopPending_{false};
    bool embeddedMode_ = false;
    bool embeddedStopRequested_ = false;
    bool embeddedCloseRequestSent_ = false;
    bool embeddedSettingsLaunchPending_ = false;
    HWND embeddedSettingsWindow_ = nullptr;
    DWORD embeddedSettingsProcessId_ = 0;
    UINT embeddedStopMessage_ = WM_APP + 180;
    UINT embeddedSettingsMessage_ = WM_APP + 181;
    UINT embeddedRegisterSettingsMessage_ = WM_APP + 182;
    UINT embeddedUnregisterSettingsMessage_ = WM_APP + 183;
};

}

#pragma once

#include <windows.h>

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "EdgeIndicator.h"
#include "Maintenance.h"
#include "SnapPreview.h"
#include "WindowController.h"
#include "ledge/update_handoff_store.hpp"

namespace ledge::native {

class WindowCoordinator final {
public:
    struct StowedEntry {
        HWND target = nullptr;
        ULONG_PTR sessionToken = 0;
        std::wstring title;
        bool isExpanded = false;
        bool isPinned = false;
        // Admission identity captured when the session started. The tray and
        // the settings companion use it to name the application behind a
        // stowed window without re-querying a process that may already be gone.
        std::wstring imagePath;
        // True when the session came from an explicit stow of an application
        // that is not in managedProcessPaths. Explicit stows stay temporary;
        // this is what keeps "colour this app" from becoming "take it over".
        bool temporary = false;
    };

    WindowCoordinator(std::filesystem::path rescuePath, AppConfig& config);

    bool Initialize(HINSTANCE instance, HWND messageWindow);
    bool Shutdown();
    // Prepare/update replay are deliberately separate from Shutdown(): the
    // old process must first persist handoff state, then visibly restore every
    // managed HWND before WinSparkle is allowed to quit it.
    bool PrepareUpdateHandoff();
    void CancelUpdateHandoff();
    maintenance::RestoreSummary RestoreAllForMaintenance();
    maintenance::RestoreSummary ReplayPendingForMaintenance();
    void SetMaintenanceMode(bool enabled) noexcept { maintenanceMode_ = enabled; }
    void SetOwnMessageWindow(HWND window);

    void ToggleForeground(HWND foreground);
    void HandleForeground(HWND window, bool revealAuthorized = false);
    void HandleDestroyed(HWND window, ULONG_PTR sessionToken,
                         ULONGLONG destroyGeneration = 0);
    void HandleMoveSizeStarted(HWND window, ULONG_PTR eventToken = 0,
                               bool isMouseDrag = true, DWORD processId = 0,
                               ULONGLONG processCreationTime = 0,
                               const std::wstring& imagePath = {},
                               ULONGLONG destroyGeneration = 0);
    void HandleMoveSizeEnded(HWND window, ULONG_PTR eventToken = 0,
                             DWORD processId = 0,
                             ULONGLONG processCreationTime = 0,
                             const std::wstring& imagePath = {},
                             ULONGLONG destroyGeneration = 0);
    void Tick();
    unsigned TickIntervalMs() const noexcept;
    // Power/display resume must audit the actual HWND frame before any
    // rehome operation. Otherwise a window moved externally while asleep can
    // be silently pulled back to its old edge.
    void AuditStowedGeometry();
    // Display topology and power-resume notifications can arrive as a burst.
    // Keep geometry audits conservative until that burst has settled.
    void BeginGeometrySettling(ULONGLONG until) noexcept;
    void RepositionStowed(bool allowDuringSettling = false);
    void ApplyConfig();

    void HandleIndicatorClick(WindowController* controller);
    void HandleIndicatorHover(WindowController* controller, bool entering);
    void HandleIndicatorPointerExited(WindowController* controller);
    void HandleIndicatorContextMenu(WindowController* controller, POINT screenPoint);

    bool IsOwnWindow(HWND window, HWND messageWindow) const;
    bool IsUsableForeground(HWND window) const;
    ULONGLONG DestroyGeneration(HWND window) const noexcept;
    ULONG_PTR DestroyEventToken(HWND window) const noexcept;
    ULONG_PTR EventToken(HWND window) const noexcept;
    bool ValidateEventToken(HWND window, ULONG_PTR eventToken,
                            DWORD processId = 0,
                            ULONGLONG processCreationTime = 0,
                            const std::wstring& imagePath = {},
                            ULONGLONG destroyGeneration = 0) const noexcept;
    bool HasStowedWindow() const;
    bool HasExpandedWindow() const;
    bool HasCleanupPending() const;
    bool IsPinned() const;
    bool TogglePinned();
    bool RevealNext();
    bool StowForeground(HWND foreground);
    std::vector<StowedEntry> StowedEntries() const;
    // Cheap state-only fingerprint for consumers that cache the taskbar
    // census. It covers exactly the managed fields used by
    // taskbar::ManagedTarget, not window titles or shell enumeration.
    std::uint64_t TaskbarStateFingerprint() const noexcept;
    bool ToggleTaskbarWindow(HWND target, DWORD processId,
        ULONGLONG processCreationTime, volatile LONG* claimState);
    bool ToggleTaskbarFallback(HWND target, ULONG_PTR expectedSessionToken);
    bool ToggleWindow(HWND target, ULONG_PTR expectedSessionToken = 0);
    // Exact taskbar-hook identity gate; never accepts a HWND alone.
    bool ToggleTaskbarWindow(HWND target, DWORD processId,
                             ULONGLONG processCreationTime);
    bool CollapseWindow(HWND target, ULONG_PTR expectedSessionToken = 0);
    bool TogglePinnedWindow(HWND target, ULONG_PTR expectedSessionToken = 0);
    bool RestoreWindow(HWND target, ULONG_PTR expectedSessionToken = 0);
    bool RestoreAll();

private:
    struct Entry {
        explicit Entry(std::filesystem::path path) : rescueStore(std::move(path)) {}

        EdgeIndicator indicator;
        ledge::core::RescueStore rescueStore;
        std::unique_ptr<WindowController> controller;
        std::size_t slot = 0;
        bool temporary = false;
        // Capture the admission identity when the session starts. Config
        // changes must not turn a transient process-query failure into a
        // destructive restore of an otherwise admitted window.
        std::wstring managedProcessPath;
    };

    std::unique_ptr<Entry> CreateEntry(std::size_t slot, bool createUi = true);
    bool ReplayEntry(std::size_t slot);
    std::filesystem::path PathForSlot(std::size_t slot) const;
    WindowController* Find(HWND target) const noexcept;
    bool IsSlotInUse(std::size_t slot) const noexcept;
    WindowController* ActiveExpanded() const noexcept;
    static bool SameEdgeGroup(const WindowController& lhs,
                              const WindowController& rhs) noexcept;
    void CollapseExpandedSiblings();
    bool Contains(WindowController* controller) const noexcept;
    void PruneInactiveEntries();
    void ReflowIndicators(bool force = true);
    bool IndicatorLayoutFingerprintMatchesCache() const;
    void CaptureIndicatorLayoutFingerprint();
    void BeginMovePreview(HWND window, bool isMouseDrag,
                          DWORD processId, ULONGLONG processCreationTime,
                          const std::wstring& imagePath,
                          ULONGLONG destroyGeneration);
    void UpdateMovePreview();
    void EndMovePreview(HWND window, ULONG_PTR eventToken,
                        DWORD processId, ULONGLONG processCreationTime,
                        const std::wstring& imagePath,
                        ULONGLONG destroyGeneration);
    void ClearMovePreview() noexcept;
    bool MatchesWindowIdentity(HWND window, DWORD processId,
                               ULONGLONG processCreationTime,
                               const std::wstring& imagePath,
                               ULONGLONG destroyGeneration) const noexcept;
    bool IsMovePreviewIdentityCurrent() const noexcept;
    bool Stow(HWND target, bool temporary);
    bool StowIfNearEdge(HWND target);

    HINSTANCE instance_ = nullptr;
    HWND messageWindow_ = nullptr;
    std::filesystem::path rescuePath_;
    ledge::core::UpdateHandoffStore updateHandoffStore_;
    AppConfig& config_;
    std::vector<std::unique_ptr<Entry>> entries_;
    std::unordered_map<HWND, ULONGLONG> destroyGenerations_;
    ULONGLONG newestDestroyGeneration_ = 0;
    HWND activeWindow_ = nullptr;
    SnapPreview snapPreview_;
    HWND movePreviewWindow_ = nullptr;
    ULONG_PTR movePreviewSessionToken_ = 0;
    RECT movePreviewStartRect_{};
    DWORD movePreviewProcessId_ = 0;
    ULONGLONG movePreviewProcessCreationTime_ = 0;
    std::wstring movePreviewImagePath_;
    std::optional<COLORREF> movePreviewAccent_;
    ULONGLONG movePreviewDestroyGeneration_ = 0;
    bool movePreviewStartValid_ = false;
    bool movePreviewArmed_ = false;
    // Armed means the window is eligible for a preview. Shown means the
    // user actually saw an edge preview during this drag and is the only
    // state that admits automatic stowing on move-size end.
    bool movePreviewShown_ = false;
    // A shell can report button-up before EVENT_SYSTEM_MOVESIZEEND. Keep a
    // first-time preview admission alive for that short hand-off window even
    // though no WindowController exists yet.
    ULONGLONG movePreviewReleaseDeadline_ = 0;
    struct IndicatorLayoutEntryState {
        bool stowed = false;
        bool visible = false;
        ULONG_PTR sessionToken = 0;
        ledge::core::Edge edge = ledge::core::Edge::left;
        RECT stowedRect{};
        std::string identity;
        std::uintptr_t monitor = 0;
        RECT workArea{};
    };

    bool reflowingIndicators_ = false;
    bool reflowPending_ = false;
    bool indicatorLayoutCacheValid_ = false;
    bool cachedIndicatorShowTab_ = false;
    double cachedIndicatorIconSize_ = 0.0;
    double cachedIndicatorRailWidth_ = 0.0;
    std::vector<IndicatorLayoutEntryState> indicatorLayoutCache_;
    ULONGLONG geometrySettlingUntil_ = 0;
    bool maintenanceMode_ = false;
};

}

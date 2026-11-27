#include "TickPolicy.h"
#include "DestroyGenerations.h"
#include "WindowCoordinator.h"

#include "Log.h"
#include "NativeStrings.h"
#include "TrayFlyout.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <unordered_map>

#include <windows.h>

namespace ledge::native {
namespace {
constexpr std::size_t kMaxRescueSlots = 32;
constexpr wchar_t kRescueStem[] = L"rescue.window.";
constexpr wchar_t kRescueSuffix[] = L".v1.json";
constexpr UINT kIndicatorExpandCommand = 41001;
constexpr UINT kIndicatorCollapseCommand = 41002;
constexpr UINT kIndicatorPinCommand = 41003;
constexpr UINT kIndicatorRestoreCommand = 41004;
constexpr ULONGLONG kMovePreviewReleaseGraceMs = 2500;
bool ShouldSkipIndicatorReflow(bool force, bool cacheValid,
                                bool fingerprintMatches) noexcept {
    return !force && cacheValid && fingerprintMatches;
}

bool QueueIndicatorReflow(bool active, bool& pending) noexcept {
    if (!active) return false;
    pending = true;
    return true;
}

ledge::core::Rect ToCoreRect(const RECT& rect) noexcept {
    return {{static_cast<double>(rect.left), static_cast<double>(rect.top)},
            {static_cast<double>(rect.right - rect.left),
             static_cast<double>(rect.bottom - rect.top)}};
}

HWND TopLevelWindow(HWND window) noexcept {
    if (!window) return nullptr;
    const HWND root = GetAncestor(window, GA_ROOT);
    return root ? root : window;
}

std::int64_t RescueNow() noexcept {
    const auto now = std::chrono::system_clock::now().time_since_epoch();
    return std::chrono::duration_cast<std::chrono::seconds>(now).count();
}

struct WindowAdmission {
    DWORD processId = 0;
    ULONGLONG processCreationTime = 0;
    std::wstring imagePath;
};

std::optional<WindowAdmission> CaptureWindowAdmission(HWND window) {
    DWORD processId = 0;
    if (GetWindowThreadProcessId(window, &processId) == 0 || processId == 0) return std::nullopt;

    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (!process) return std::nullopt;

    FILETIME creation{}, exit{}, kernel{}, user{};
    const BOOL timed = GetProcessTimes(process, &creation, &exit, &kernel, &user);
    std::wstring path(1024, L'\0');
    DWORD size = static_cast<DWORD>(path.size());
    while (timed && !QueryFullProcessImageNameW(process, 0, path.data(), &size)) {
        if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || path.size() >= 32768) {
            CloseHandle(process);
            return std::nullopt;
        }
        path.resize(path.size() * 2);
        size = static_cast<DWORD>(path.size());
    }
    CloseHandle(process);
    if (!timed || size == 0 || size >= path.size()) return std::nullopt;
    path.resize(size);
    return WindowAdmission{
        .processId = processId,
        .processCreationTime = (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) |
                               static_cast<ULONGLONG>(creation.dwLowDateTime),
        .imagePath = std::move(path),
    };
}

std::optional<std::wstring> ProcessImagePath(HWND window) {
    const auto admission = CaptureWindowAdmission(window);
    return admission.has_value() ? std::optional<std::wstring>(admission->imagePath) : std::nullopt;
}

bool SameWindowAdmission(const WindowAdmission& expected,
                         const WindowAdmission& actual) noexcept {
    return expected.processId == actual.processId &&
           expected.processCreationTime == actual.processCreationTime &&
           expected.imagePath == actual.imagePath;
}

bool MovedEnoughForSnap(const RECT& start, bool startValid, const RECT& current,
                        UINT dpi) noexcept {
    if (!startValid) return false;
    const UINT effectiveDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    const LONG threshold = std::max<LONG>(5, MulDiv(
        5, static_cast<int>(effectiveDpi), USER_DEFAULT_SCREEN_DPI));
    return std::abs(current.left - start.left) >= threshold ||
           std::abs(current.top - start.top) >= threshold;
}
}

WindowCoordinator::WindowCoordinator(std::filesystem::path rescuePath, AppConfig& config)
    : rescuePath_(std::move(rescuePath)),
      updateHandoffStore_(rescuePath_.parent_path() / L"update-handoff.v1.txt"),
      config_(config) {}

std::filesystem::path WindowCoordinator::PathForSlot(std::size_t slot) const {
    if (slot == 0) return rescuePath_;
    const auto directory = rescuePath_.parent_path();
    return directory / (std::wstring(kRescueStem) + std::to_wstring(slot) + kRescueSuffix);
}

std::unique_ptr<WindowCoordinator::Entry> WindowCoordinator::CreateEntry(std::size_t slot, bool createUi) {
    auto entry = std::make_unique<Entry>(PathForSlot(slot));
    entry->slot = slot;
    entry->controller = std::make_unique<WindowController>(entry->indicator, entry->rescueStore,
                                                            config_);
    entry->controller->SetOwnMessageWindow(messageWindow_);
    if (geometrySettlingUntil_ > GetTickCount64()) {
        entry->controller->BeginGeometrySettling(geometrySettlingUntil_);
    }
    auto* controller = entry->controller.get();
    if (!createUi) return entry;
    if (!entry->indicator.Create(
            instance_, messageWindow_,
            [this, controller] { HandleIndicatorClick(controller); PostMessageW(messageWindow_, WM_NULL, 0, 0); },
            [this, controller](bool entering) { HandleIndicatorHover(controller, entering); PostMessageW(messageWindow_, WM_NULL, 0, 0); },
            [this, controller](POINT point) { HandleIndicatorContextMenu(controller, point); PostMessageW(messageWindow_, WM_NULL, 0, 0); },
            [this, controller] { HandleIndicatorPointerExited(controller); PostMessageW(messageWindow_, WM_NULL, 0, 0); })) {
        return nullptr;
    }
    if (!controller->InitializePinControl(instance_, messageWindow_)) {
        entry->indicator.Destroy();
        return nullptr;
    }
    entry->indicator.ApplyAppearance(config_);
    return entry;
}

bool WindowCoordinator::ReplayEntry(std::size_t slot) {
    const auto path = PathForSlot(slot);
    std::error_code error;
    if (!std::filesystem::exists(path, error) || error) return false;
    auto entry = CreateEntry(slot);
    if (!entry) return false;
    const bool replayed = entry->controller->ReplayPending();
    if (!entry->controller->IsStowed()) {
        // ReplayPending() may have consumed a record because the target was
        // already reachable. Do not retain an inert entry or consume a rescue
        // slot in that case.
        entry->indicator.Destroy();
        return replayed;
    }
    if (const auto imagePath = ProcessImagePath(entry->controller->target())) {
        entry->managedProcessPath = *imagePath;
    }
    activeWindow_ = entry->controller->target();
    entries_.push_back(std::move(entry));
    return replayed;
}

bool WindowCoordinator::PrepareUpdateHandoff() {
    if (maintenanceMode_) return false;

    std::vector<Entry*> candidates;
    candidates.reserve(entries_.size());
    for (const auto& entry : entries_) {
        if (entry->controller->HasUpdateHandoffState()) {
            candidates.push_back(entry.get());
        }
    }
    std::sort(candidates.begin(), candidates.end(),
              [](const Entry* lhs, const Entry* rhs) { return lhs->slot < rhs->slot; });

    std::vector<ledge::core::UpdateHandoffRecord> records;
    records.reserve(candidates.size());
    for (const Entry* entry : candidates) {
        const auto record = entry->controller->CaptureUpdateHandoff(entry->slot, entry->temporary);
        if (!record.has_value()) {
            Log(L"Update handoff capture failed for slot %zu; update shutdown remains blocked",
                entry->slot);
            if (!updateHandoffStore_.clear()) {
                Log(L"Could not clear the incomplete update handoff after capture failure");
            }
            return false;
        }
        records.push_back(*record);
    }

    if (!updateHandoffStore_.save(records, RescueNow())) {
        Log(L"Update handoff store write failed; update shutdown remains blocked");
        return false;
    }
    if (records.empty()) {
        Log(L"Update handoff prepared with no managed edge sessions");
    } else {
        Log(L"Update handoff prepared for %zu managed edge sessions", records.size());
    }
    return true;
}

void WindowCoordinator::CancelUpdateHandoff() {
    if (!updateHandoffStore_.clear()) {
        Log(L"Could not clear the pending update handoff after shutdown cancellation");
    }
}

bool WindowCoordinator::Initialize(HINSTANCE instance, HWND messageWindow) {
    instance_ = instance;
    messageWindow_ = messageWindow;
    if (!snapPreview_.Create(instance_, messageWindow_)) {
        // The preview is an enhancement to the drag lifecycle. Keep the
        // persistent indicator and tray usable when a restricted desktop
        // refuses this auxiliary popup.
        Log(L"Snap preview could not be created; drag previews are disabled");
    }
    for (std::size_t slot = 0; slot < kMaxRescueSlots; ++slot) ReplayEntry(slot);

    const auto handoffRead = updateHandoffStore_.read();
    if (handoffRead.status == ledge::core::UpdateHandoffReadStatus::valid) {
        const auto records = updateHandoffStore_.loadAll(RescueNow());
        for (const auto& record : records) {
            const HWND target = reinterpret_cast<HWND>(
                static_cast<ULONG_PTR>(record.windowHandle));
            if (auto* existing = Find(target); existing) {
                const bool stateMatches = record.expanded
                    ? existing->IsExpanded()
                    : existing->IsStowed();
                if (stateMatches && existing->MatchesUpdateHandoffIdentity(record)) {
                    for (auto& managed : entries_) {
                        if (managed->controller.get() == existing) {
                            managed->temporary = record.temporary;
                            break;
                        }
                    }
                    if (updateHandoffStore_.remove(record)) {
                        Log(L"Consumed update handoff already recovered by rescue replay for HWND %p",
                            target);
                    } else {
                        Log(L"Update handoff already recovered for HWND %p but record cleanup failed",
                            target);
                    }
                } else {
                    Log(L"Deferred duplicate update handoff for already-managed HWND %p: identity/state mismatch",
                        target);
                }
                continue;
            }

            std::size_t slot = 0;
            for (; slot < kMaxRescueSlots && IsSlotInUse(slot); ++slot) {}
            if (slot == kMaxRescueSlots) {
                Log(L"Update handoff retained: no free native session slot");
                continue;
            }

            auto entry = CreateEntry(slot);
            if (!entry || !entry->controller->RestoreFromUpdateHandoff(record)) {
                if (entry) entry->indicator.Destroy();
                Log(L"Update handoff retained for HWND %p: strict replay failed", target);
                continue;
            }
            entry->temporary = record.temporary;
            if (const auto imagePath = ProcessImagePath(record.expanded
                                                            ? entry->controller->target()
                                                            : target)) {
                entry->managedProcessPath = *imagePath;
            }
            activeWindow_ = record.expanded ? target : activeWindow_;
            entries_.push_back(std::move(entry));
            if (!updateHandoffStore_.remove(record)) {
                Log(L"Update handoff replayed for HWND %p but record cleanup failed; retaining record",
                    target);
            } else {
                Log(L"Consumed update handoff for HWND %p", target);
            }
        }
    } else if (handoffRead.status != ledge::core::UpdateHandoffReadStatus::missing) {
        Log(L"Update handoff replay unavailable; store status=%d",
            static_cast<int>(handoffRead.status));
    }

    ReflowIndicators();
    return true;
}

void WindowCoordinator::SetOwnMessageWindow(HWND window) {
    messageWindow_ = window;
    for (const auto& entry : entries_) entry->controller->SetOwnMessageWindow(window);
}

WindowController* WindowCoordinator::Find(HWND target) const noexcept {
    target = TopLevelWindow(target);
    for (const auto& entry : entries_) {
        if (TopLevelWindow(entry->controller->target()) == target) {
            return entry->controller.get();
        }
    }
    return nullptr;
}

bool WindowCoordinator::IsSlotInUse(std::size_t slot) const noexcept {
    return std::any_of(entries_.begin(), entries_.end(), [slot](const auto& entry) {
        return entry->slot == slot;
    });
}

WindowController* WindowCoordinator::ActiveExpanded() const noexcept {
    if (auto* controller = Find(activeWindow_); controller && controller->IsExpanded()) {
        return controller;
    }
    for (const auto& entry : entries_) {
        if (entry->controller->IsExpanded()) return entry->controller.get();
    }
    return nullptr;
}

bool WindowCoordinator::SameEdgeGroup(const WindowController& lhs,
                                      const WindowController& rhs) noexcept {
    if (lhs.edge() != rhs.edge()) return false;
    const HMONITOR leftMonitor = MonitorFromRect(&lhs.stowedRect(), MONITOR_DEFAULTTONEAREST);
    const HMONITOR rightMonitor = MonitorFromRect(&rhs.stowedRect(), MONITOR_DEFAULTTONEAREST);
    return leftMonitor != nullptr && leftMonitor == rightMonitor;
}

void WindowCoordinator::CollapseExpandedSiblings() {
    WindowController* winner = ActiveExpanded();
    if (!winner) return;

    for (const auto& entry : entries_) {
        auto* candidate = entry->controller.get();
        if (candidate == winner || !candidate->IsExpanded() ||
            !SameEdgeGroup(*winner, *candidate)) {
            continue;
        }
        // A pin is a user-owned expansion intent. Automatic sibling
        // arbitration must respect it; only an explicit user command may
        // temporarily release a pin while collapsing.
        if (!candidate->IsPinned()) candidate->CollapseExplicitly();
    }
}

bool WindowCoordinator::Contains(WindowController* controller) const noexcept {
    if (!controller) return false;
    return std::any_of(entries_.begin(), entries_.end(), [controller](const auto& entry) {
        return entry->controller.get() == controller;
    });
}

void WindowCoordinator::PruneInactiveEntries() {
    for (auto it = entries_.begin(); it != entries_.end();) {
        auto* controller = (*it)->controller.get();
        if (controller->IsStowed() || controller->HasCleanupPending()) {
            ++it;
            continue;
        }

        const HWND target = controller->target();
        (*it)->indicator.Destroy();
        if (activeWindow_ == target) activeWindow_ = nullptr;
        it = entries_.erase(it);
    }
}

bool WindowCoordinator::Stow(HWND target, bool temporaryIfUnmanaged) {
    if (maintenanceMode_) return false;
    target = TopLevelWindow(target);
    if (!target) return false;
    if (auto* existing = Find(target)) {
        activeWindow_ = target;
        if (existing->HasCleanupPending()) {
            if (!existing->RetryPendingCleanup()) return false;
            PruneInactiveEntries();
        } else {
            return existing->ToggleIndicator();
        }
    }
    if (!WindowController::IsUsableTarget(target, messageWindow_, nullptr)) {
        Log(L"Rejected coordinator stow target %p", target);
        return false;
    }
    const auto admission = CaptureWindowAdmission(target);
    if (!admission.has_value()) {
        Log(L"Could not establish an admission identity for HWND %p", target);
        return false;
    }
    for (std::size_t slot = 0; slot < kMaxRescueSlots; ++slot) {
        if (IsSlotInUse(slot)) continue;
        auto entry = CreateEntry(slot);
        if (!entry) continue;
        entry->managedProcessPath = admission->imagePath;
        const bool stowed = entry->controller->Stow(
            target, admission->processId, admission->processCreationTime);
        // A failed stow can retain a live session when rollback or cleanup
        // fails. Keep its owner/indicator for recovery, and never repeat the
        // same HWND transaction in the remaining rescue slots.
        if (!stowed && !entry->controller->IsStowed() &&
            !entry->controller->HasCleanupPending()) {
            entry->indicator.Destroy();
            return false;
        }
        entry->temporary = temporaryIfUnmanaged &&
                           !config_.IsManagedProcessPath(admission->imagePath);
        activeWindow_ = target;
        entries_.push_back(std::move(entry));
        ReflowIndicators();
        return stowed;
    }
    Log(L"Could not stow HWND %p; target was rejected or all rescue slots are occupied", target);
    return false;
}

void WindowCoordinator::ToggleForeground(HWND foreground) {
    foreground = TopLevelWindow(foreground);
    if (!IsUsableForeground(foreground)) {
        Log(L"Ignoring invalid foreground toggle target %p", foreground);
        return;
    }
    if (auto* controller = Find(foreground); controller && controller->IsStowed()) {
        activeWindow_ = foreground;
        controller->ToggleIndicator();
        PruneInactiveEntries();
        return;
    }
    Stow(foreground, true);
}

void WindowCoordinator::HandleForeground(HWND window, bool revealAuthorized) {
    window = TopLevelWindow(window);
    // Keep the last managed interaction as the tray target when focus moves
    // to an unrelated application. A foreground notification for a normal
    // window must not make tray pin/unpin operate on an arbitrary sibling.
    if (Find(window)) activeWindow_ = window;
    for (const auto& entry : entries_) {
        entry->controller->HandleForeground(window, revealAuthorized);
    }
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
}

void WindowCoordinator::HandleDestroyed(HWND window, ULONG_PTR sessionToken,
                                        ULONGLONG destroyGeneration) {
    const HWND destroyedTopLevel = TopLevelWindow(window);
    const ULONGLONG currentGeneration = DestroyGeneration(destroyedTopLevel);
    const ULONGLONG eventGeneration = destroyGeneration != 0
        ? destroyGeneration
        : currentGeneration + 1;
    if (destroyedTopLevel == movePreviewWindow_ &&
        ((sessionToken != 0 && sessionToken == movePreviewSessionToken_) ||
         (sessionToken == 0 && movePreviewDestroyGeneration_ != 0 &&
          movePreviewDestroyGeneration_ == eventGeneration))) {
        // A managed preview is owned by the move session token captured at
        // MOVESIZESTART. A late destroy notification for an older generation
        // must not clear a new drag that reused the same HWND. Unbound
        // previews use the source-event generation as the corresponding
        // identity guard.
        ClearMovePreview();
    }
    if (window) {
        auto& generation = destroyGenerations_[window];
        generation = eventGeneration > generation ? eventGeneration : generation + 1;
        if (generation == 0) ++generation;
        newestDestroyGeneration_ = std::max(newestDestroyGeneration_, generation);
        PruneDestroyGenerations(destroyGenerations_, newestDestroyGeneration_,
                                movePreviewWindow_);
    }
    for (auto it = entries_.begin(); it != entries_.end();) {
        auto& controller = (*it)->controller;
        if (controller->target() != window) {
            ++it;
            continue;
        }
        controller->HandleDestroyed(window, sessionToken);
        if (!controller->IsStowed() && !controller->HasCleanupPending()) {
            (*it)->indicator.Destroy();
            it = entries_.erase(it);
        } else {
            ++it;
        }
    }
    if (activeWindow_ == window) activeWindow_ = nullptr;
    PruneInactiveEntries();
    ReflowIndicators();
}

void WindowCoordinator::HandleMoveSizeEnded(HWND window, ULONG_PTR eventToken,
                                             DWORD processId,
                                             ULONGLONG processCreationTime,
                                             const std::wstring& imagePath,
                                             ULONGLONG destroyGeneration) {
    window = TopLevelWindow(window);
    auto* controller = Find(window);
    if ((processId != 0 || processCreationTime != 0 || !imagePath.empty() ||
         destroyGeneration != 0) &&
        !MatchesWindowIdentity(window, processId, processCreationTime, imagePath,
                               destroyGeneration)) {
        Log(L"Ignoring move/size end for a changed window identity on HWND %p", window);
        EndMovePreview(window, eventToken, processId, processCreationTime, imagePath,
                       destroyGeneration);
        return;
    }
    if (eventToken != 0) {
        if (!controller || !controller->MatchesEventToken(window, eventToken)) {
            Log(L"Ignoring move/size end for stale session on HWND %p", window);
            return;
        }
    }
    if (controller && !controller->IsUserMoveInProgress()) {
        // END is authorized only by a START that the controller explicitly
        // admitted as a user move. Ledge's own SetWindowPos writes and target
        // application reactions can emit a token-bearing START/END pair while
        // stowing; treating that unmatched END as user intent immediately
        // releases an already off-screen HWND.
        Log(L"Ignoring move/size end without an admitted user move for HWND %p", window);
        EndMovePreview(window, eventToken, processId, processCreationTime, imagePath,
                       destroyGeneration);
        return;
    }
    // Keep the preview admission alive until StowIfNearEdge() samples the
    // final drop frame. The preview is only a hint, but it is the shared
    // eligibility gate for automatic edge-stow.
    StowIfNearEdge(window);
    EndMovePreview(window, eventToken, processId, processCreationTime, imagePath,
                   destroyGeneration);
    PruneInactiveEntries();
    ReflowIndicators();
}

void WindowCoordinator::HandleMoveSizeStarted(HWND window, ULONG_PTR eventToken,
                                              bool isMouseDrag, DWORD processId,
                                              ULONGLONG processCreationTime,
                                              const std::wstring& imagePath,
                                              ULONGLONG destroyGeneration) {
    window = TopLevelWindow(window);
    auto* controller = Find(window);
    if (controller && eventToken != 0 && !controller->MatchesEventToken(window, eventToken)) {
        Log(L"Ignoring move/size start for stale session on HWND %p", window);
        return;
    }
    BeginMovePreview(window, isMouseDrag, processId, processCreationTime, imagePath,
                     destroyGeneration);
    if (controller) {
        controller->HandleMoveSizeStarted(window, eventToken, isMouseDrag);
    }
}

bool WindowCoordinator::StowIfNearEdge(HWND target) {
    if (maintenanceMode_) return false;
    target = TopLevelWindow(target);
    if (!target) return false;
    if (auto* existing = Find(target)) {
        if (existing->HasCleanupPending()) {
            if (!existing->RetryPendingCleanup()) return false;
            PruneInactiveEntries();
        } else {
            const bool previewAdmission =
                movePreviewWindow_ == target && movePreviewArmed_ && movePreviewShown_ &&
                movePreviewStartValid_ && IsMovePreviewIdentityCurrent();
            return existing->StowIfNearEdge(target, 0, 0, previewAdmission);
        }
    }
    if (!WindowController::IsUsableTarget(target, messageWindow_, nullptr)) {
        Log(L"Rejected coordinator edge-stow target %p", target);
        return false;
    }
    const auto admission = CaptureWindowAdmission(target);
    if (!admission.has_value() || !config_.IsManagedProcessPath(admission->imagePath)) {
        Log(L"Ignoring automatic edge-stow for unmanaged HWND %p", target);
        return false;
    }

    // Automatic edge-stow is admitted only for the same mouse-drag preview
    // that the user saw. This prevents a late/unbound move-size event from
    // creating a rescue entry for a window that is not near an edge.
    if (movePreviewWindow_ != target || !movePreviewArmed_ || !movePreviewShown_ ||
        !movePreviewStartValid_ || !IsMovePreviewIdentityCurrent()) {
        Log(L"Automatic edge-stow not-near-edge for HWND %p: no eligible preview", target);
        return false;
    }

    RECT finalFrame{};
    const UINT dpi = GetDpiForWindow(target);
    const auto snapEdge = WindowController::SnapEdgeForWindow(
        target, messageWindow_, nullptr, &finalFrame, nullptr);
    if (!snapEdge.has_value() ||
        !MovedEnoughForSnap(movePreviewStartRect_, movePreviewStartValid_, finalFrame, dpi)) {
        Log(L"Automatic edge-stow not-near-edge for HWND %p", target);
        return false;
    }

    std::optional<std::size_t> freeSlot;
    for (std::size_t slot = 0; slot < kMaxRescueSlots; ++slot) {
        if (!IsSlotInUse(slot)) {
            freeSlot = slot;
            break;
        }
    }
    if (!freeSlot.has_value()) {
        Log(L"Automatic edge-stow no-slot for HWND %p", target);
        return false;
    }

    auto entry = CreateEntry(*freeSlot);
    if (!entry) {
        Log(L"Automatic edge-stow init-failure for HWND %p slot %zu", target, *freeSlot);
        return false;
    }
    entry->managedProcessPath = admission->imagePath;
    const bool stowed = entry->controller->StowIfNearEdge(
        target, admission->processId, admission->processCreationTime, true);
    if (!stowed) {
        if (WindowController::SnapEdgeForWindow(target, messageWindow_, nullptr).has_value()) {
            Log(L"Automatic edge-stow rescue-failure for HWND %p", target);
        } else {
            Log(L"Automatic edge-stow not-near-edge after final recheck for HWND %p", target);
        }
        if (!entry->controller->IsStowed() && !entry->controller->HasCleanupPending()) {
            entry->indicator.Destroy();
            return false;
        }
        // Failed rollback still needs its live controller and rescue slot.
    }
    entry->temporary = false;
    activeWindow_ = target;
    entries_.push_back(std::move(entry));
    ReflowIndicators();
    return stowed;
}

void WindowCoordinator::BeginMovePreview(HWND window, bool isMouseDrag,
                                         DWORD processId,
                                         ULONGLONG processCreationTime,
                                         const std::wstring& imagePath,
                                         ULONGLONG destroyGeneration) {
    ClearMovePreview();
    if (!isMouseDrag) return;

    // ClearMovePreview() above already reset every field of the previous drag.
    movePreviewWindow_ = TopLevelWindow(window);

    if (!movePreviewWindow_ || IsOwnWindow(movePreviewWindow_, messageWindow_)) return;
    if (!GetWindowRect(movePreviewWindow_, &movePreviewStartRect_)) return;
    movePreviewStartValid_ = true;

    const auto admission = CaptureWindowAdmission(movePreviewWindow_);
    if (!admission.has_value()) {
        ClearMovePreview();
        return;
    }
    // Carry the source-event identity into the preview. This prevents a late
    // MOVESIZEEND or a recycled HWND from keeping a preview for another
    // process instance alive.
    movePreviewProcessId_ = processId != 0 ? processId : admission->processId;
    movePreviewProcessCreationTime_ = processCreationTime != 0
        ? processCreationTime : admission->processCreationTime;
    movePreviewImagePath_ = imagePath.empty() ? admission->imagePath : imagePath;
    movePreviewDestroyGeneration_ = destroyGeneration != 0
        ? destroyGeneration : DestroyGeneration(movePreviewWindow_);
    if (movePreviewDestroyGeneration_ != 0) {
        auto& generation = destroyGenerations_[movePreviewWindow_];
        if (generation < movePreviewDestroyGeneration_) {
            generation = movePreviewDestroyGeneration_;
        }
    }
    if (!MatchesWindowIdentity(movePreviewWindow_, movePreviewProcessId_,
                               movePreviewProcessCreationTime_, movePreviewImagePath_,
                               movePreviewDestroyGeneration_)) {
        ClearMovePreview();
        return;
    }

    // Match macOS SnapDragController: previews are available for already
    // managed sessions and for applications admitted by the current
    // allow-list, but never for arbitrary windows.
    if (auto* controller = Find(movePreviewWindow_)) {
        movePreviewSessionToken_ = controller->sessionToken();
        // A managed window can be expanded when the user starts the next
        // drag. It still has the same admission and session identity, so the
        // edge preview must remain available for re-stow or release-in-place.
        // IsStowed() covers that case: an expanded placement is a stowed one.
        movePreviewArmed_ = controller->IsStowed();
        return;
    }
    if (!WindowController::IsUsableTarget(movePreviewWindow_, messageWindow_, nullptr)) {
        movePreviewWindow_ = nullptr;
        movePreviewStartValid_ = false;
        return;
    }
    movePreviewArmed_ = config_.IsManagedProcessPath(movePreviewImagePath_);
}

void WindowCoordinator::UpdateMovePreview() {
    if (!movePreviewArmed_ || !movePreviewWindow_ || !movePreviewStartValid_) {
        movePreviewShown_ = false;
        snapPreview_.Tick();
        return;
    }
    if (!IsMovePreviewIdentityCurrent()) {
        ClearMovePreview();
        return;
    }
    if ((GetAsyncKeyState(VK_LBUTTON) & 0x8000) == 0) {
        const ULONGLONG now = GetTickCount64();
        // MOVESIZEEND is delivered after the pointer is released on some
        // shells. Keep the admission identity until that event samples the
        // final frame; otherwise a valid last-frame preview is lost before
        // the coordinator can decide whether to re-stow the window.
        if (auto* controller = Find(movePreviewWindow_);
            controller && controller->IsUserMoveInProgress()) {
            if (movePreviewReleaseDeadline_ == 0) {
                movePreviewReleaseDeadline_ = now + kMovePreviewReleaseGraceMs;
            }
            snapPreview_.Hide();
            snapPreview_.Tick();
            if (now < movePreviewReleaseDeadline_) return;
        } else if (movePreviewShown_) {
            // On the first drag of an admitted application there is no controller
            // yet. A timer tick can therefore observe button-up before the
            // queued MOVESIZEEND creates the controller. Preserve the preview
            // identity for a bounded hand-off window; the matching end event will
            // consume it, while a lost event still gets cleaned up.
            if (movePreviewReleaseDeadline_ == 0) {
                movePreviewReleaseDeadline_ = now + kMovePreviewReleaseGraceMs;
            }
            snapPreview_.Hide();
            snapPreview_.Tick();
            if (now < movePreviewReleaseDeadline_) return;
        }
        ClearMovePreview();
        return;
    }
    movePreviewReleaseDeadline_ = 0;
    if (auto* controller = Find(movePreviewWindow_);
        controller && !controller->IsUserMoveInProgress()) {
        // WinEvent delivery is asynchronous and a MOVESIZEEND can be lost
        // when a shell surface or a modal loop takes over. Do not keep a
        // transient preview alive after the controller has already released
        // the user-move session.
        ClearMovePreview();
        return;
    }
    if (!IsWindow(movePreviewWindow_) || IsIconic(movePreviewWindow_)) {
        movePreviewShown_ = false;
        snapPreview_.Hide();
        snapPreview_.Tick();
        return;
    }

    RECT current{};
    RECT workArea{};
    const UINT dpi = GetDpiForWindow(movePreviewWindow_);
    const auto edge = WindowController::SnapEdgeForWindow(
        movePreviewWindow_, messageWindow_, nullptr, &current, &workArea);
    if (!edge.has_value() ||
        !MovedEnoughForSnap(movePreviewStartRect_, movePreviewStartValid_, current, dpi)) {
        movePreviewShown_ = false;
        snapPreview_.Hide();
        snapPreview_.Tick();
        return;
    }

    auto* controller = Find(movePreviewWindow_);
    const auto customColor = config_.ConfiguredIndicatorColor(movePreviewImagePath_);
    // AppAccentColor loads the app icon through the shell. Resolve it once per
    // drag instead of on every 8 ms preview tick, which made drags stutter.
    if (!controller && !customColor && !movePreviewAccent_) {
        movePreviewAccent_ = EdgeIndicator::AppAccentColor(movePreviewImagePath_);
    }
    const COLORREF accent = controller
        ? controller->accentColor()
        : (customColor ? *customColor : *movePreviewAccent_);
    movePreviewShown_ = snapPreview_.Show(
        current, workArea, *edge == ledge::core::Edge::right, dpi, accent);
    snapPreview_.Tick();
}

void WindowCoordinator::EndMovePreview(HWND window, ULONG_PTR eventToken,
                                       DWORD processId,
                                       ULONGLONG processCreationTime,
                                       const std::wstring& imagePath,
                                       ULONGLONG destroyGeneration) {
    const HWND topLevel = TopLevelWindow(window);
    if (topLevel != movePreviewWindow_) return;
    // An old end event must not dismiss a newer drag on a reused HWND.
    if ((eventToken != 0 && eventToken != movePreviewSessionToken_) ||
        (processId != 0 && processId != movePreviewProcessId_) ||
        (processCreationTime != 0 && processCreationTime != movePreviewProcessCreationTime_) ||
        (!imagePath.empty() && imagePath != movePreviewImagePath_) ||
        destroyGeneration != movePreviewDestroyGeneration_) {
        return;
    }
    if ((processId != 0 || processCreationTime != 0 || !imagePath.empty() ||
         destroyGeneration != 0) &&
        !MatchesWindowIdentity(topLevel, processId, processCreationTime, imagePath,
                               destroyGeneration)) {
        return;
    }
    if (eventToken != 0) {
        if (auto* controller = Find(topLevel);
            controller && !controller->MatchesEventToken(topLevel, eventToken)) {
            if (!controller->IsUserMoveInProgress()) ClearMovePreview();
            return;
        }
    } else if (auto* controller = Find(topLevel);
               controller && !controller->IsUserMoveInProgress()) {
        ClearMovePreview();
        return;
    }
    ClearMovePreview();
}

void WindowCoordinator::ClearMovePreview() noexcept {
    snapPreview_.Hide();
    movePreviewWindow_ = nullptr;
    movePreviewSessionToken_ = 0;
    movePreviewStartRect_ = {};
    movePreviewProcessId_ = 0;
    movePreviewProcessCreationTime_ = 0;
    movePreviewImagePath_.clear();
    movePreviewAccent_.reset();
    movePreviewDestroyGeneration_ = 0;
    movePreviewStartValid_ = false;
    movePreviewArmed_ = false;
    movePreviewShown_ = false;
    movePreviewReleaseDeadline_ = 0;
}

bool WindowCoordinator::MatchesWindowIdentity(HWND window, DWORD processId,
                                               ULONGLONG processCreationTime,
                                               const std::wstring& imagePath,
                                               ULONGLONG destroyGeneration) const noexcept {
    if (!window || processId == 0 || processCreationTime == 0 || imagePath.empty()) {
        return false;
    }
    if (destroyGeneration != 0 && DestroyGeneration(window) != destroyGeneration) {
        return false;
    }
    const auto actual = CaptureWindowAdmission(window);
    if (!actual.has_value()) return false;
    return actual->processId == processId &&
           actual->processCreationTime == processCreationTime &&
           actual->imagePath == imagePath;
}

// Live drag polls at 125Hz: DestroyGeneration + IsWindow + PID guard reuse without per-tick OpenProcess; EndMovePreview/Stow run full MatchesWindowIdentity.
bool WindowCoordinator::IsMovePreviewIdentityCurrent() const noexcept {
    if (!movePreviewWindow_ || movePreviewProcessId_ == 0 ||
        movePreviewProcessCreationTime_ == 0 || movePreviewImagePath_.empty()) {
        return false;
    }
    if (movePreviewDestroyGeneration_ != 0 &&
        DestroyGeneration(movePreviewWindow_) != movePreviewDestroyGeneration_) {
        return false;
    }
    if (!IsWindow(movePreviewWindow_)) return false;
    DWORD pid = 0;
    GetWindowThreadProcessId(movePreviewWindow_, &pid);
    return pid == movePreviewProcessId_;
}

unsigned WindowCoordinator::TickIntervalMs() const noexcept {
    bool animating = movePreviewWindow_ != nullptr || snapPreview_.NeedsFastTick();
    for (const auto& entry : entries_) {
        animating = animating || entry->controller->NeedsFastTick();
    }
    return WindowTickInterval(animating, !entries_.empty());
}

void WindowCoordinator::Tick() {
    for (const auto& entry : entries_) entry->controller->Tick();
    UpdateMovePreview();
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators(false);
}

void WindowCoordinator::AuditStowedGeometry() {
    for (const auto& entry : entries_) entry->controller->AuditStowedGeometry();
    PruneInactiveEntries();
    ReflowIndicators();
}

void WindowCoordinator::BeginGeometrySettling(ULONGLONG until) noexcept {
    if (until > geometrySettlingUntil_) geometrySettlingUntil_ = until;
    for (const auto& entry : entries_) {
        entry->controller->BeginGeometrySettling(geometrySettlingUntil_);
    }
}

void WindowCoordinator::RepositionStowed(bool allowDuringSettling) {
    snapPreview_.Hide();
    for (const auto& entry : entries_) {
        entry->controller->RepositionStowed(allowDuringSettling);
    }
    PruneInactiveEntries();
    ReflowIndicators();
}

void WindowCoordinator::ApplyConfig() {
    if (movePreviewWindow_) {
        const auto admission = CaptureWindowAdmission(movePreviewWindow_);
        if (!admission.has_value() || !config_.IsManagedProcessPath(admission->imagePath)) {
            ClearMovePreview();
        }
    }
    for (const auto& entry : entries_) entry->indicator.ApplyAppearance(config_);
    for (const auto& entry : entries_) {
        if (entry->temporary || entry->managedProcessPath.empty() ||
            config_.IsManagedProcessPath(entry->managedProcessPath)) {
            continue;
        }
        Log(L"Restoring HWND %p because its application was removed from automatic management",
            entry->controller->target());
        entry->controller->Restore();
    }
    PruneInactiveEntries();
    ReflowIndicators();
}

void WindowCoordinator::HandleIndicatorClick(WindowController* controller) {
    if (!Contains(controller)) return;
    activeWindow_ = controller->target();
    controller->HandleIndicatorClick();
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
}

void WindowCoordinator::HandleIndicatorHover(WindowController* controller, bool entering) {
    if (!Contains(controller)) return;
    if (entering) activeWindow_ = controller->target();
    controller->HandleIndicatorHover(entering);
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
}

void WindowCoordinator::HandleIndicatorPointerExited(WindowController* controller) {
    if (!Contains(controller)) return;
    controller->HandleIndicatorPointerExited();
}

void WindowCoordinator::HandleIndicatorContextMenu(WindowController* controller, POINT screenPoint) {
    if (!Contains(controller)) return;
    const HWND commandTarget = controller->target();
    const ULONG_PTR commandSession = controller->sessionToken();
    activeWindow_ = commandTarget;

    // TrackPopupMenu temporarily activates the hidden message host. Preserve
    // the real foreground window and its process identity, then restore it
    // only if the command did not perform its own focus handoff. This is the
    // same foreground guard used by the tray menu, kept local to this native
    // context-menu path so the UI thread never sleeps while waiting.
    HWND menuForeground = GetForegroundWindow();
    const ULONG_PTR menuForegroundDestroyGeneration = DestroyGeneration(menuForeground);
    std::optional<WindowAdmission> menuForegroundIdentity;
    if (WindowController::IsUsableTarget(menuForeground, messageWindow_, nullptr)) {
        menuForegroundIdentity = CaptureWindowAdmission(menuForeground);
    }
    const auto restoreMenuForeground = [&]() {
        if (!menuForegroundIdentity.has_value() ||
            !WindowController::IsUsableTarget(menuForeground, messageWindow_, nullptr)) {
            return false;
        }
        const auto currentIdentity = CaptureWindowAdmission(menuForeground);
        if (!currentIdentity.has_value() ||
            !SameWindowAdmission(*menuForegroundIdentity, *currentIdentity) ||
            DestroyGeneration(menuForeground) != menuForegroundDestroyGeneration) {
            Log(L"Skipped indicator-menu foreground restore for stale HWND %p", menuForeground);
            return false;
        }
        if (!SetForegroundWindow(menuForeground) || GetForegroundWindow() != menuForeground) {
            Log(L"SetForegroundWindow(indicator menu restore) failed or was denied for %p: %lu",
                menuForeground, GetLastError());
            return false;
        }
        return true;
    };

    // Same resolution as App::DialogLanguage; the coordinator only exists after config load.
    const auto language = strings::ResolveLanguage(
        config_.language, true, PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_CHINESE);
    const auto tr = [language](strings::TrayLabel label) { return strings::TrayText(label, language); };
    HMENU menu = CreatePopupMenu();
    if (!menu) return;
    if (controller->IsExpanded()) {
        AppendMenuW(menu, MF_STRING, kIndicatorPinCommand,
                    tr(controller->IsPinned() ? strings::TrayLabel::indicatorUnpin
                                              : strings::TrayLabel::keepOpen));
        AppendMenuW(menu, MF_STRING, kIndicatorCollapseCommand, tr(strings::TrayLabel::indicatorCollapse));
    } else {
        AppendMenuW(menu, MF_STRING, kIndicatorExpandCommand, tr(strings::TrayLabel::indicatorExpand));
    }
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kIndicatorRestoreCommand, tr(strings::TrayLabel::indicatorPutBack));

    if (messageWindow_ && !SetForegroundWindow(messageWindow_)) {
        Log(L"SetForegroundWindow(indicator menu) failed: %lu", GetLastError());
    }
    MatchMenusToAppTheme();
    const UINT command = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD,
                                        screenPoint.x, screenPoint.y, 0,
                                        messageWindow_, nullptr);
    DestroyMenu(menu);
    if (messageWindow_) PostMessageW(messageWindow_, WM_NULL, 0, 0);

    // The menu pumps messages: the original controller may have been pruned
    // and its address reused. Resolve the captured HWND + session anew rather
    // than treating a matching pointer as proof of identity.
    if (commandSession != 0) {
        if (command == kIndicatorPinCommand) {
            TogglePinnedWindow(commandTarget, commandSession);
        } else if (command == kIndicatorCollapseCommand) {
            CollapseWindow(commandTarget, commandSession);
        } else if (command == kIndicatorExpandCommand) {
            ToggleWindow(commandTarget, commandSession);
        } else if (command == kIndicatorRestoreCommand) {
            RestoreWindow(commandTarget, commandSession);
        }
    }
    if (messageWindow_ && GetForegroundWindow() == messageWindow_) restoreMenuForeground();
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
}

void WindowCoordinator::ReflowIndicators(bool force) {
    // SetSegment() refreshes hover state synchronously. A hover callback can
    // request another reflow while the current group is being laid out. Queue
    // one follow-up pass instead of dropping the request or recursing.
    if (QueueIndicatorReflow(reflowingIndicators_, reflowPending_)) return;

    if (!force) {
        const bool fingerprintMatches = IndicatorLayoutFingerprintMatchesCache();
        if (ShouldSkipIndicatorReflow(false, indicatorLayoutCacheValid_,
                                      fingerprintMatches)) {
            return;
        }
    }

    do {
        reflowPending_ = false;
        reflowingIndicators_ = true;
        struct GroupKey {
            std::uintptr_t monitor = 0;
            int edge = 0;

            bool operator<(const GroupKey& other) const noexcept {
                if (monitor != other.monitor) return monitor < other.monitor;
                return edge < other.edge;
            }
        };

        std::map<GroupKey, std::vector<Entry*>> groups;
        for (const auto& entry : entries_) {
            // Hidden entries are deliberately absent from the visible rail:
            // user moves, minimize suspension, and failed display rehomes
            // all hide their indicator while their controller remains alive.
            // Reserving a segment for them makes visible siblings appear to
            // jump or leave unexplained gaps.
            if (!entry->controller->IsStowed() ||
                !entry->controller->IsIndicatorVisible()) {
                continue;
            }
            const RECT& frame = entry->controller->stowedRect();
            const HMONITOR monitor = MonitorFromRect(&frame, MONITOR_DEFAULTTONEAREST);
            const GroupKey key{
                reinterpret_cast<std::uintptr_t>(monitor),
                entry->controller->edge() == ledge::core::Edge::left ? 0 : 1};
            groups[key].push_back(entry.get());
        }

        for (auto& [key, group] : groups) {
            const HMONITOR monitor = reinterpret_cast<HMONITOR>(key.monitor);
            MONITORINFO info{};
            info.cbSize = sizeof(info);
            if (!monitor || !GetMonitorInfoW(monitor, &info)) continue;

            std::sort(group.begin(), group.end(), [](const Entry* lhs, const Entry* rhs) {
                const RECT& left = lhs->controller->stowedRect();
                const RECT& right = rhs->controller->stowedRect();
                if (left.top != right.top) return left.top < right.top;
                if (left.left != right.left) return left.left < right.left;
                return lhs->controller->sessionToken() < rhs->controller->sessionToken();
            });
            std::vector<ledge::core::EdgeMember> members;
            members.reserve(group.size());
            for (const auto* entry : group) {
                const RECT& frame = entry->controller->stowedRect();
                // Session tokens are stable for the lifetime of a managed
                // entry, unlike HWND values which Windows may recycle.
                const auto id = static_cast<std::uint64_t>(
                    entry->controller->sessionToken());
                std::string identity = entry->controller->identity();
                if (identity.empty()) identity = "hwnd:" + std::to_string(id);
                members.push_back({id, std::move(identity), static_cast<double>(frame.top),
                                   static_cast<double>(frame.bottom - frame.top)});
            }
            if (group.size() == 1) {
                group.front()->indicator.ClearSegment();
                group.front()->indicator.SetOrdinal(0);
                continue;
            }

            const auto segments = ledge::core::deriveSegments(members, ToCoreRect(info.rcWork));
            std::unordered_map<std::uint64_t, ledge::core::EdgeSegment> byId;
            for (const auto& segment : segments) byId.emplace(segment.id, segment);
            for (auto* entry : group) {
                const auto id = static_cast<std::uint64_t>(
                    entry->controller->sessionToken());
                const auto segment = byId.find(id);
                if (segment == byId.end()) continue;
                entry->indicator.SetOrdinal(segment->second.ordinal);
                entry->indicator.SetSegment(
                    static_cast<LONG>(std::lround(segment->second.top)),
                    static_cast<LONG>(std::lround(segment->second.height)));
            }
        }
        reflowingIndicators_ = false;
        CaptureIndicatorLayoutFingerprint();
    } while (reflowPending_);
}

bool WindowCoordinator::IndicatorLayoutFingerprintMatchesCache() const {
    if (!indicatorLayoutCacheValid_ ||
        config_.indicatorShowTab != cachedIndicatorShowTab_ ||
        config_.indicatorIconSize != cachedIndicatorIconSize_ ||
        config_.indicatorRailWidth != cachedIndicatorRailWidth_ ||
        entries_.size() != indicatorLayoutCache_.size()) {
        return false;
    }

    for (std::size_t index = 0; index < entries_.size(); ++index) {
        const auto* controller = entries_[index]->controller.get();
        const auto& cached = indicatorLayoutCache_[index];
        const bool stowed = controller->IsStowed();
        const bool visible = stowed && controller->IsIndicatorVisible();
        if (cached.stowed != stowed || cached.visible != visible) return false;
        if (!stowed) continue;

        const RECT& frame = controller->stowedRect();
        if (cached.sessionToken != controller->sessionToken() ||
            cached.edge != controller->edge() ||
            cached.stowedRect.left != frame.left ||
            cached.stowedRect.top != frame.top ||
            cached.stowedRect.right != frame.right ||
            cached.stowedRect.bottom != frame.bottom ||
            cached.identity != controller->identity()) {
            return false;
        }
        if (!visible) continue;

        const HMONITOR monitor = MonitorFromRect(&frame, MONITOR_DEFAULTTONEAREST);
        if (cached.monitor != reinterpret_cast<std::uintptr_t>(monitor)) return false;
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (!monitor || !GetMonitorInfoW(monitor, &info)) return false;
        if (cached.workArea.left != info.rcWork.left ||
            cached.workArea.top != info.rcWork.top ||
            cached.workArea.right != info.rcWork.right ||
            cached.workArea.bottom != info.rcWork.bottom) {
            return false;
        }
    }
    return true;
}

void WindowCoordinator::CaptureIndicatorLayoutFingerprint() {
    indicatorLayoutCache_.clear();
    indicatorLayoutCache_.reserve(entries_.size());
    cachedIndicatorShowTab_ = config_.indicatorShowTab;
    cachedIndicatorIconSize_ = config_.indicatorIconSize;
    cachedIndicatorRailWidth_ = config_.indicatorRailWidth;

    for (const auto& entry : entries_) {
        const auto* controller = entry->controller.get();
        IndicatorLayoutEntryState state;
        state.stowed = controller->IsStowed();
        state.visible = state.stowed && controller->IsIndicatorVisible();
        if (state.stowed) {
            state.sessionToken = controller->sessionToken();
            state.edge = controller->edge();
            state.stowedRect = controller->stowedRect();
            state.identity = controller->identity();
        }
        if (state.visible) {
            const HMONITOR monitor = MonitorFromRect(
                &state.stowedRect, MONITOR_DEFAULTTONEAREST);
            state.monitor = reinterpret_cast<std::uintptr_t>(monitor);
            MONITORINFO info{};
            info.cbSize = sizeof(info);
            if (!monitor || !GetMonitorInfoW(monitor, &info)) {
                indicatorLayoutCacheValid_ = false;
                indicatorLayoutCache_.clear();
                return;
            }
            state.workArea = info.rcWork;
        }
        indicatorLayoutCache_.push_back(std::move(state));
    }
    indicatorLayoutCacheValid_ = true;
}

ULONG_PTR WindowCoordinator::DestroyEventToken(HWND window) const noexcept {
    if (auto* controller = Find(window)) return controller->DestroyEventToken(window);
    return 0;
}

ULONG_PTR WindowCoordinator::EventToken(HWND window) const noexcept {
    if (auto* controller = Find(window)) return controller->EventToken(TopLevelWindow(window));
    return 0;
}

bool WindowCoordinator::ValidateEventToken(HWND window, ULONG_PTR eventToken,
                                           DWORD processId,
                                           ULONGLONG processCreationTime,
                                           const std::wstring& imagePath,
                                           ULONGLONG destroyGeneration) const noexcept {
    const HWND topLevel = TopLevelWindow(window);
    if ((processId != 0 || processCreationTime != 0 || !imagePath.empty() ||
         destroyGeneration != 0) &&
        !MatchesWindowIdentity(topLevel, processId, processCreationTime, imagePath,
                               destroyGeneration)) {
        return false;
    }
    if (auto* controller = Find(topLevel)) {
        if (eventToken != 0) return controller->MatchesEventToken(topLevel, eventToken);
        // Some WinEvent paths can reach the coordinator without a token even
        // though the managed controller did receive MOVESIZESTART. Accept
        // that end only while the controller owns an active user move; an
        // idle managed controller must still reject stale zero-token events.
        return controller->IsUserMoveInProgress();
    }
    // A zero token identifies a window that was not managed when the event was
    // queued. It is safe only while it is still unmanaged; a newly stowed
    // session must not inherit stale foreground/move notifications.
    return eventToken == 0;
}

bool WindowCoordinator::IsOwnWindow(HWND window, HWND messageWindow) const {
    if (!window) return true;
    if (window == messageWindow || WindowController::IsLedgeOwnedWindow(window)) return true;
    for (const auto& entry : entries_) {
        if (entry->controller->IsOwnWindow(window)) return true;
    }
    return false;
}

bool WindowCoordinator::IsUsableForeground(HWND window) const {
    return WindowController::IsUsableTarget(window, messageWindow_, nullptr);
}

ULONGLONG WindowCoordinator::DestroyGeneration(HWND window) const noexcept {
    const auto it = destroyGenerations_.find(window);
    return it == destroyGenerations_.end() ? 0 : it->second;
}

bool WindowCoordinator::HasStowedWindow() const {
    return std::any_of(entries_.begin(), entries_.end(), [](const auto& entry) {
        return entry->controller->IsStowed();
    });
}

bool WindowCoordinator::HasExpandedWindow() const { return ActiveExpanded() != nullptr; }

bool WindowCoordinator::HasCleanupPending() const {
    return std::any_of(entries_.begin(), entries_.end(), [](const auto& entry) {
        return entry->controller->HasCleanupPending();
    });
}

bool WindowCoordinator::IsPinned() const {
    auto* active = ActiveExpanded();
    return active && active->IsPinned();
}

bool WindowCoordinator::TogglePinned() {
    auto* active = ActiveExpanded();
    if (!active) return false;
    const bool result = active->TogglePinned();
    ReflowIndicators();
    return result;
}

bool WindowCoordinator::RevealNext() {
    std::vector<WindowController*> candidates;
    for (const auto& entry : entries_) {
        if (entry->controller->IsStowed()) candidates.push_back(entry->controller.get());
    }
    if (candidates.empty()) return false;
    std::sort(candidates.begin(), candidates.end(), [](const auto* lhs, const auto* rhs) {
        const RECT& left = lhs->stowedRect();
        const RECT& right = rhs->stowedRect();
        if (left.top != right.top) return left.top < right.top;
        if (lhs->edge() != rhs->edge()) return lhs->edge() == ledge::core::Edge::left;
        return reinterpret_cast<std::uintptr_t>(lhs->target()) <
               reinterpret_cast<std::uintptr_t>(rhs->target());
    });

    std::size_t next = 0;
    for (std::size_t index = 0; index < candidates.size(); ++index) {
        if (candidates[index]->target() == activeWindow_) {
            next = (index + 1) % candidates.size();
            break;
        }
    }
    activeWindow_ = candidates[next]->target();
    const bool revealed = candidates[next]->ToggleIndicator();
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
    return revealed;
}

bool WindowCoordinator::StowForeground(HWND foreground) {
    if (maintenanceMode_) return false;
    foreground = TopLevelWindow(foreground);
    if (!IsUsableForeground(foreground)) {
        Log(L"Ignoring invalid foreground stow target %p", foreground);
        return false;
    }
    if (auto* controller = Find(foreground)) {
        activeWindow_ = foreground;
        if (controller->IsExpanded()) return controller->CollapseExplicitly();
        return controller->IsStowed();
    }
    return Stow(foreground, true);
}

std::vector<WindowCoordinator::StowedEntry> WindowCoordinator::StowedEntries() const {
    std::vector<StowedEntry> result;
    for (const auto& entry : entries_) {
        const auto* controller = entry->controller.get();
        if (!controller->IsStowed()) continue;

        StowedEntry item;
        item.target = controller->target();
        item.sessionToken = controller->sessionToken();
        wchar_t title[256]{};
        const int length = GetWindowTextW(
            item.target, title, static_cast<int>(sizeof(title) / sizeof(title[0])));
        if (length > 0) item.title.assign(title, static_cast<std::size_t>(length));
        item.isExpanded = controller->IsExpanded();
        item.isPinned = controller->IsPinned();
        item.imagePath = entry->managedProcessPath;
        item.temporary = entry->temporary;
        result.push_back(std::move(item));
    }
    return result;
}

std::uint64_t WindowCoordinator::TaskbarStateFingerprint() const noexcept {
    constexpr std::uint64_t kOffset = 1469598103934665603ULL;
    constexpr std::uint64_t kPrime = 1099511628211ULL;
    std::uint64_t hash = kOffset;
    const auto mix = [&hash, kPrime](std::uint64_t value) noexcept {
        hash ^= value;
        hash *= kPrime;
    };

    std::size_t stowedCount = 0;
    for (const auto& entry : entries_) {
        const auto* controller = entry->controller.get();
        if (controller && controller->IsStowed()) ++stowedCount;
    }
    mix(static_cast<std::uint64_t>(stowedCount));

    // Keep this list aligned with the fields copied into ManagedTarget by
    // App::CaptureTaskbarTargets. It catches controller-side mutations that do
    // not pass through App::InvalidateTaskbarTargets, without doing a Win32
    // enumeration or allocating strings on the 8 ms timer.
    for (const auto& entry : entries_) {
        const auto* controller = entry->controller.get();
        if (!controller || !controller->IsStowed()) continue;
        mix(static_cast<std::uint64_t>(
            reinterpret_cast<std::uintptr_t>(controller->target())));
        mix(static_cast<std::uint64_t>(controller->sessionToken()));
        mix(controller->IsExpanded() ? 1ULL : 0ULL);
    }
    return hash;
}

bool WindowCoordinator::ToggleTaskbarWindow(HWND target, DWORD processId,
                                             ULONGLONG processCreationTime, volatile LONG* claimState) {
    if (maintenanceMode_ || !target || processId == 0 || processCreationTime == 0) return false;
    for (const auto& entry : entries_) {
        auto* controller = entry->controller.get();
        if (!controller || !controller->IsStowed() || controller->target() != target) continue;
        const ULONG_PTR session = controller->sessionToken();
        // The pipe identifies the process instance; acquire its current image
        // path locally to satisfy the full event identity contract. Passing the
        // default empty path would reject every otherwise-valid taskbar click.
        const auto admission = CaptureWindowAdmission(target);
        if (!admission || admission->processId != processId ||
            admission->processCreationTime != processCreationTime ||
            !ValidateEventToken(target, session, processId, processCreationTime,
                                admission->imagePath)) {
            Log(L"Ignoring taskbar hook for stale identity on HWND %p", target);
            return false;
        }
        if (!claimState || InterlockedCompareExchange(claimState, 1, 0) != 0) return false;
        // Irrevocable ownership: never ask Explorer to replay after this point.
        activeWindow_ = target;
        const bool toggled = controller->ToggleTaskbar();
        Log(L"Taskbar explicit toggle on %p: %ls", target, toggled ? L"accepted" : L"failed");
        PruneInactiveEntries();
        CollapseExpandedSiblings();
        ReflowIndicators();
        return true;
    }
    return false;
}

bool WindowCoordinator::ToggleWindow(HWND target, ULONG_PTR expectedSessionToken) {
    target = TopLevelWindow(target);
    auto* controller = Find(target);
    if (!controller || !controller->IsStowed()) return false;
    if (expectedSessionToken != 0 && controller->sessionToken() != expectedSessionToken) {
        Log(L"Ignoring tray command for stale managed session on HWND %p", target);
        return false;
    }
    activeWindow_ = target;
    const bool toggled = controller->ToggleIndicator();
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
    return toggled;
}

bool WindowCoordinator::ToggleTaskbarFallback(HWND target, ULONG_PTR expectedSessionToken) {
    target = TopLevelWindow(target);
    auto* controller = Find(target);
    if (!controller || !controller->IsStowed()) return false;
    if (expectedSessionToken == 0 || controller->sessionToken() != expectedSessionToken) {
        Log(L"Ignoring tray command for stale taskbar session on HWND %p", target);
        return false;
    }
    activeWindow_ = target;
    const bool toggled = controller->ToggleTaskbar();
    PruneInactiveEntries();
    CollapseExpandedSiblings();
    ReflowIndicators();
    return toggled;
}

bool WindowCoordinator::CollapseWindow(HWND target, ULONG_PTR expectedSessionToken) {
    target = TopLevelWindow(target);
    auto* controller = Find(target);
    if (!controller || !controller->IsStowed()) return false;
    if (expectedSessionToken != 0 && controller->sessionToken() != expectedSessionToken) {
        Log(L"Ignoring tray collapse command for stale managed session on HWND %p", target);
        return false;
    }
    activeWindow_ = target;
    const bool collapsed = controller->CollapseExplicitly();
    PruneInactiveEntries();
    ReflowIndicators();
    return collapsed;
}

bool WindowCoordinator::TogglePinnedWindow(HWND target, ULONG_PTR expectedSessionToken) {
    target = TopLevelWindow(target);
    auto* controller = Find(target);
    if (!controller || !controller->IsStowed()) return false;
    if (expectedSessionToken != 0 && controller->sessionToken() != expectedSessionToken) {
        Log(L"Ignoring tray pin command for stale managed session on HWND %p", target);
        return false;
    }
    activeWindow_ = target;
    const bool toggled = controller->TogglePinned();
    ReflowIndicators();
    return toggled;
}

bool WindowCoordinator::RestoreWindow(HWND target, ULONG_PTR expectedSessionToken) {
    target = TopLevelWindow(target);
    auto* controller = Find(target);
    if (!controller || !controller->IsStowed()) return false;
    if (expectedSessionToken != 0 && controller->sessionToken() != expectedSessionToken) {
        Log(L"Ignoring tray restore command for stale managed session on HWND %p", target);
        return false;
    }
    activeWindow_ = target;
    const bool restored = controller->Restore();
    PruneInactiveEntries();
    ReflowIndicators();
    return restored;
}

bool WindowCoordinator::RestoreAll() {
    const auto hasRescueRecord = [](const Entry& entry) {
        const auto result = entry.rescueStore.read();
        return result.status != ledge::core::RescueReadStatus::missing &&
               !(result.status == ledge::core::RescueReadStatus::valid &&
                 result.records.empty());
    };

    bool allRestored = true;
    for (const auto& entry : entries_) {
        auto* controller = entry->controller.get();
        const bool wasStowed = controller->IsStowed();
        if (!wasStowed && !controller->HasCleanupPending()) {
            if (hasRescueRecord(*entry)) {
                allRestored = false;
                Log(L"Restore-all retained rescue state for HWND %p", controller->target());
            }
            continue;
        }

        bool geometryRestored = !wasStowed;
        if (wasStowed) {
            // Restore() returns false both when moving the window failed and
            // when the move succeeded but rescue cleanup was denied. A live
            // cleanup-pending state proves the geometry phase completed.
            const bool restoreResult = controller->Restore();
            const bool cleanupPending = controller->HasCleanupPending();
            geometryRestored = restoreResult || cleanupPending;
            if (!geometryRestored) {
                allRestored = false;
                Log(L"Restore-all could not restore geometry for HWND %p",
                    controller->target());
                continue;
            }
        }

        bool cleanupSucceeded = true;
        if (controller->HasCleanupPending()) {
            // RestoreAll can be retried while the target is still alive. Do a
            // synchronous retry here instead of making a cleanup-only failure
            // look like a successful no-op on the next invocation.
            cleanupSucceeded = controller->RetryPendingCleanup();
        }

        const bool cleanupPending = controller->HasCleanupPending();
        const bool rescueRecordPresent = hasRescueRecord(*entry);
        if (!cleanupSucceeded || cleanupPending || rescueRecordPresent) {
            allRestored = false;
            if (cleanupPending) {
                Log(L"Restore-all restored geometry for HWND %p, but rescue cleanup remains pending",
                    controller->target());
            } else if (rescueRecordPresent) {
                Log(L"Restore-all retained durable rescue state for HWND %p",
                    controller->target());
            } else {
                Log(L"Restore-all could not finish cleanup for HWND %p",
                    controller->target());
            }
        }
        if (!geometryRestored || controller->IsStowed()) allRestored = false;
    }

    // Keep live stowed and cleanup-pending entries, and also retain a durable
    // rescue record when a failed identity/target check cleared the in-memory
    // target. Successful entries can still be removed as before.
    for (auto it = entries_.begin(); it != entries_.end();) {
        auto* controller = (*it)->controller.get();
        if (controller->IsStowed() || controller->HasCleanupPending() ||
            hasRescueRecord(**it)) {
            ++it;
            continue;
        }

        const HWND target = controller->target();
        (*it)->indicator.Destroy();
        if (activeWindow_ == target) activeWindow_ = nullptr;
        it = entries_.erase(it);
    }
    ReflowIndicators();
    return allRestored;
}

maintenance::RestoreSummary WindowCoordinator::RestoreAllForMaintenance() {
    // Reuse the coordinator's existing restore transaction. The summary below
    // deliberately re-reads the durable store with the typed API: the legacy
    // load() compatibility method is not allowed to turn corruption into an
    // empty store during maintenance.
    (void)RestoreAll();

    bool unresolved = false;
    bool unknown = false;
    bool cleanupPending = false;
    for (const auto& entry : entries_) {
        const auto result = entry->rescueStore.read();
        if (result.status == ledge::core::RescueReadStatus::ioError ||
            result.status == ledge::core::RescueReadStatus::corrupt ||
            result.status == ledge::core::RescueReadStatus::tooLarge) {
            unknown = true;
        } else if (result.status == ledge::core::RescueReadStatus::valid &&
                   !result.records.empty()) {
            unresolved = true;
        }
        if (entry->controller->IsStowed()) unresolved = true;
        cleanupPending = cleanupPending || entry->controller->HasCleanupPending();
    }

    // Startup can leave a rescue file without a live Entry after ReplayEntry
    // failed. Scan those slots through the same no-UI path before reporting
    // maintenance safe; the typed read below never treats corrupt data as an
    // empty file.
    const auto orphanSummary = ReplayPendingForMaintenance();
    if (orphanSummary.status == maintenance::Status::unknown) unknown = true;
    if (orphanSummary.status == maintenance::Status::unresolved) unresolved = true;
    cleanupPending = cleanupPending || orphanSummary.cleanupPending;

    return maintenance::RestoreSummary{
        .status = unknown ? maintenance::Status::unknown
                          : (unresolved ? maintenance::Status::unresolved
                                        : maintenance::Status::safe),
        .cleanupPending = cleanupPending,
    };
}

maintenance::RestoreSummary WindowCoordinator::ReplayPendingForMaintenance() {
    bool unresolved = false;
    bool unknown = false;
    bool cleanupPending = false;

    for (std::size_t slot = 0; slot < kMaxRescueSlots; ++slot) {
        // RestoreAll() may have discarded a failed startup ReplayEntry after
        // leaving the durable record untouched. Revisit every orphan slot,
        // but never create a second controller for an entry still owned by
        // this live coordinator.
        if (IsSlotInUse(slot)) continue;
        const auto path = PathForSlot(slot);
        ledge::core::RescueStore store(path);
        const auto before = store.read();
        if (before.status == ledge::core::RescueReadStatus::missing) continue;
        if (before.status == ledge::core::RescueReadStatus::ioError ||
            before.status == ledge::core::RescueReadStatus::corrupt ||
            before.status == ledge::core::RescueReadStatus::tooLarge) {
            unknown = true;
            continue;
        }
        if (before.records.empty()) continue;

        // Maintenance has no tray, hooks, timers, or indicator HWNDs. The
        // WindowController still performs the normal exact rescue identity
        // check and geometry restore; only its presentation surface is absent.
        auto entry = CreateEntry(slot, false);
        if (!entry) {
            unknown = true;
            continue;
        }
        (void)entry->controller->ReplayPending();
        auto after = entry->rescueStore.read();
        if (after.status == ledge::core::RescueReadStatus::ioError ||
            after.status == ledge::core::RescueReadStatus::corrupt ||
            after.status == ledge::core::RescueReadStatus::tooLarge) {
            unknown = true;
        } else if (after.status == ledge::core::RescueReadStatus::valid &&
                   !after.records.empty()) {
            // ReplayPending deliberately keeps a record when the target is
            // unavailable. Only the controller's exact mismatch check may
            // discard it; unknown/unavailable identity remains unresolved.
            if (entry->controller->DiscardUnreplayableRescueForMaintenance()) {
                after = entry->rescueStore.read();
            }
            if (after.status == ledge::core::RescueReadStatus::ioError ||
                after.status == ledge::core::RescueReadStatus::corrupt ||
                after.status == ledge::core::RescueReadStatus::tooLarge) {
                unknown = true;
            } else if (after.status == ledge::core::RescueReadStatus::valid &&
                       !after.records.empty()) {
                unresolved = true;
            }
        }
        if (entry->controller->IsStowed()) unresolved = true;
        cleanupPending = cleanupPending || entry->controller->HasCleanupPending();
    }

    return maintenance::RestoreSummary{
        .status = unknown ? maintenance::Status::unknown
                          : (unresolved ? maintenance::Status::unresolved
                                        : maintenance::Status::safe),
        .cleanupPending = cleanupPending,
    };
}

bool WindowCoordinator::Shutdown() {
    snapPreview_.Hide();
    snapPreview_.Destroy();
    movePreviewWindow_ = nullptr;
    movePreviewStartRect_ = {};
    movePreviewStartValid_ = false;
    movePreviewArmed_ = false;
    movePreviewShown_ = false;
    movePreviewReleaseDeadline_ = 0;
    const auto hasRescueRecord = [](const Entry& entry) {
        const auto result = entry.rescueStore.read();
        return result.status != ledge::core::RescueReadStatus::missing &&
               !(result.status == ledge::core::RescueReadStatus::valid &&
                 result.records.empty());
    };

    bool allRestored = true;
    for (auto it = entries_.begin(); it != entries_.end();) {
        auto& entry = *it;
        auto* controller = entry->controller.get();
        const bool wasStowed = controller->IsStowed();
        bool geometryRestored = !wasStowed;
        bool cleanupSucceeded = !controller->HasCleanupPending();

        if (wasStowed) {
            // Restore() reports false both when geometry restoration fails and
            // when geometry succeeds but rescue cleanup is temporarily
            // denied. Keep those outcomes separate: a pending cleanup after a
            // false return proves that the window has already left the
            // managed edge state and only the cleanup phase remains.
            const bool restoreResult = controller->Restore();
            const bool cleanupPending = controller->HasCleanupPending();
            geometryRestored = restoreResult || cleanupPending;

            if (!geometryRestored) {
                Log(L"Shutdown could not restore geometry for HWND %p", controller->target());
            }

            // App::Shutdown() stops the normal timer before reaching this
            // method, so perform one synchronous retry while the controller
            // and its identity are still alive. RetryPendingCleanup() keeps
            // the rescue record when it cannot finish, preserving the
            // replayable state for the next process launch.
            if (cleanupPending) {
                cleanupSucceeded = controller->RetryPendingCleanup();
            }
        } else if (controller->HasCleanupPending()) {
            // This also covers a repeated or interrupted release that left a
            // non-stowed controller with cleanup work before shutdown.
            cleanupSucceeded = controller->RetryPendingCleanup();
        }

        const bool cleanupPending = controller->HasCleanupPending();
        const bool rescueRecordPresent = hasRescueRecord(*entry);
        if (!cleanupSucceeded || cleanupPending || rescueRecordPresent) {
            allRestored = false;
            if (cleanupPending) {
                Log(L"Shutdown restored geometry for HWND %p, but rescue cleanup remains pending",
                    controller->target());
            } else if (rescueRecordPresent) {
                Log(L"Shutdown retained durable rescue state for HWND %p",
                    controller->target());
            } else {
                Log(L"Shutdown could not finish cleanup for HWND %p", controller->target());
            }
        }

        // Do not let cleanup success mask a geometry failure. Keep every
        // unresolved entry so a repeated Shutdown() can retry live cleanup or
        // continue reporting a durable rescue record. Indicators are still
        // destroyed because shutdown has ended the UI surface.
        const bool complete = geometryRestored && cleanupSucceeded &&
                              !controller->IsStowed() && !cleanupPending &&
                              !rescueRecordPresent;
        entry->indicator.Destroy();
        if (!complete) {
            allRestored = false;
            ++it;
            continue;
        }

        if (activeWindow_ == controller->target()) activeWindow_ = nullptr;
        it = entries_.erase(it);
    }
    activeWindow_ = nullptr;
    reflowingIndicators_ = false;
    reflowPending_ = false;
    return allRestored;
}

}

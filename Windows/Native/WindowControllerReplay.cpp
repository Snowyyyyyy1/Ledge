// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for update handoff capture/restore and rescue replay at startup
// [POS]: rebuilds placement_ from a persisted record after an update or a crash
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

std::optional<ledge::core::UpdateHandoffRecord>
WindowController::CaptureUpdateHandoff(std::size_t order, bool temporary) const {
    if (!IsStowed() || !target_ || !IsWindow(target_) || animation_.has_value() ||
        maximizedSuspended_ || minimizedRevealQueued_ ||
        !HasValidTarget() || !IsWindowVisible(target_) || IsIconic(target_) ||
        !IsValidRect(originalRect_) || !IsValidRect(stowedRect_)) {
        return std::nullopt;
    }

    RECT current{};
    if (!GetWindowRectChecked(target_, current)) return std::nullopt;

    ledge::core::Rect display{};
    ledge::core::Rect work{};
    if (rescueRecord_.has_value() &&
        CoreRectIsValid(rescueRecord_->displayFrame) &&
        CoreRectIsValid(rescueRecord_->workFrame)) {
        display = rescueRecord_->displayFrame;
        work = rescueRecord_->workFrame;
    } else {
        const HMONITOR monitor = MonitorFromWindow(target_, MONITOR_DEFAULTTONEAREST);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (!monitor || !GetMonitorInfoW(monitor, &info)) return std::nullopt;
        display = ToCoreRect(info.rcMonitor);
        work = ToCoreRect(info.rcWork);
    }
    if (!CoreRectIsValid(display) || !CoreRectIsValid(work)) return std::nullopt;

    const ledge::core::Rect original = ToCoreRect(originalRect_);
    const ledge::core::Rect stowed = ToCoreRect(stowedRect_);
    if (!CoreRectIsValid(original) || !CoreRectIsValid(stowed)) return std::nullopt;

    ledge::core::Rect expanded = {};
    if (IsExpandedPlacement()) {
        expanded = ToCoreRect(current);
    } else if (IsValidRect(expandedRect_)) {
        expanded = ToCoreRect(expandedRect_);
    } else {
        const auto origin = ledge::core::expandedOrigin(edge_, original, work);
        if (!BuildRect(origin, originalRect_.right - originalRect_.left,
                       originalRect_.bottom - originalRect_.top, current)) {
            return std::nullopt;
        }
        expanded = ToCoreRect(current);
    }
    if (!CoreRectIsValid(expanded)) return std::nullopt;

    ledge::core::UpdateHandoffRecord record;
    record.windowHandle = reinterpret_cast<std::uint64_t>(target_);
    record.processId = targetProcessId_;
    record.processCreationTime = targetProcessCreationTime_;
    record.imagePath = targetImagePath_;
    record.originalFrame = original;
    record.displayFrame = display;
    record.workFrame = work;
    record.stowedFrame = stowed;
    record.expandedFrame = expanded;
    record.dpi = targetDpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : targetDpi_;
    record.edge = edge_;
    record.expanded = IsExpandedPlacement();
    record.pinned = IsExpandedPlacement() && pinned_;
    record.temporary = temporary;
    record.order = static_cast<std::uint32_t>(order);
    record.updatedAt = UnixNow();
    return record;
}

bool WindowController::MatchesUpdateHandoffIdentity(
    const ledge::core::UpdateHandoffRecord& record) const {
    if (!target_ || !IsWindow(target_) ||
        reinterpret_cast<std::uint64_t>(target_) != record.windowHandle) {
        return false;
    }
    DWORD processId = 0;
    if (GetWindowThreadProcessId(target_, &processId) == 0 ||
        processId != record.processId) {
        return false;
    }
    const auto startTime = ProcessStartTime(processId);
    const auto imagePath = ProcessImagePath(processId);
    return startTime.has_value() && imagePath.has_value() &&
           *startTime == record.processCreationTime &&
           *imagePath == record.imagePath &&
           targetProcessId_ == record.processId &&
           targetProcessCreationTime_ == record.processCreationTime &&
           targetImagePath_ == record.imagePath;
}

bool WindowController::RestoreFromUpdateHandoff(
    const ledge::core::UpdateHandoffRecord& record) {
    if (target_ || IsStowed() || IsExpandedPlacement() || animation_.has_value()) return false;

    HWND target = reinterpret_cast<HWND>(static_cast<ULONG_PTR>(record.windowHandle));
    if (!target || !IsWindow(target) ||
        reinterpret_cast<std::uint64_t>(target) != record.windowHandle) {
        Log(L"Update handoff rejected invalid HWND identity");
        return false;
    }

    DWORD processId = 0;
    if (GetWindowThreadProcessId(target, &processId) == 0 ||
        processId != record.processId) {
        Log(L"Update handoff rejected HWND %p: process id mismatch", target);
        return false;
    }
    const auto startTime = ProcessStartTime(processId);
    const auto imagePath = ProcessImagePath(processId);
    if (!startTime.has_value() || !imagePath.has_value() ||
        *startTime != record.processCreationTime || *imagePath != record.imagePath) {
        Log(L"Update handoff rejected HWND %p: process admission mismatch", target);
        return false;
    }

    RECT current{};
    if (!GetWindowRectChecked(target, current) || !IsWindowVisible(target) ||
        IsIconic(target) || !HasVisibleMonitorIntersection(current)) {
        Log(L"Update handoff deferred for HWND %p: target is not visibly recoverable", target);
        return false;
    }

    RECT original{}, stowed{}, expanded{};
    if (!RectFromCore(record.originalFrame, original) ||
        !RectFromCore(record.stowedFrame, stowed) ||
        !RectFromCore(record.expandedFrame, expanded)) {
        Log(L"Update handoff rejected HWND %p: invalid geometry payload", target);
        return false;
    }

    MonitorBoundsSearch search{record.displayFrame, nullptr};
    EnumDisplayMonitors(nullptr, nullptr, &FindMonitorWithBounds,
                        reinterpret_cast<LPARAM>(&search));
    if (!search.match) {
        Log(L"Update handoff deferred for HWND %p: display bounds no longer match", target);
        return false;
    }
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(search.match, &info)) return false;
    if (!RectMatchesCoreBounds(info.rcMonitor, record.displayFrame) ||
        !RectMatchesCoreBounds(info.rcWork, record.workFrame)) {
        Log(L"Update handoff deferred for HWND %p: monitor work area no longer matches", target);
        return false;
    }

    const UINT dpi = record.dpi == 0 ? USER_DEFAULT_SCREEN_DPI : record.dpi;
    const auto rescue = BuildRescueRecord(
        target, processId, *startTime, *imagePath, original, stowed, record.edge,
        info.rcMonitor, info.rcWork, dpi);
    if (!rescue.has_value()) return false;

    target_ = target;
    targetProcessId_ = processId;
    targetProcessCreationTime_ = *startTime;
    targetImagePath_ = *imagePath;
    originalRect_ = original;
    stowedRect_ = stowed;
    expandedRect_ = {};
    edge_ = record.edge;
    targetDpi_ = dpi;
    placement_ = Placement::floating;
    stowedFromMaximize_ = false;
    maximizedSuspended_ = false;
    pinned_ = false;
    minimizedRevealQueued_ = false;
    rescueRecord_ = *rescue;
    rescueRecord_->updatedAt = UnixNow();
    rescueRollbackPending_.reset();
    rescueRollbackRemovalPending_ = false;
    rescueRollbackRemovalExpected_.reset();
    rescueRollbackRetryAt_ = 0;
    rescueCleanupPending_ = false;
    sessionToken_ = NextSessionToken();

    if (!rescueStore_.upsert(*rescueRecord_, rescueRecord_->updatedAt)) {
        Log(L"Update handoff could not persist rescue identity for HWND %p", target_);
        target_ = nullptr;
        rescueRecord_.reset();
        return false;
    }

    HANDLE ownerStart = nullptr;
    if (const auto currentStart = ProcessStartTime(GetCurrentProcessId());
        currentStart.has_value()) {
        ownerStart = OwnerStartMarker(*currentStart);
    }
    if (!RestoreStowProperties(target_, Marker(), GetCurrentProcessId(), sessionToken_, ownerStart)) {
        Log(L"Update handoff could not install rescue identity for HWND %p", target_);
        RemoveStowProperties(target_);
        rescueStore_.remove(*rescueRecord_);
        target_ = nullptr;
        rescueRecord_.reset();
        return false;
    }

    // SetWindowPos uses SWP_NOACTIVATE | SWP_NOZORDER. The old process has
    // already restored the HWND visibly, so this replay can park/reposition it
    // without stealing foreground focus or exposing an intermediate state.
    const RECT destination = record.expanded ? expanded : stowed;
    if (!MoveTarget(destination, L"update handoff replay")) {
        Log(L"Update handoff retained for HWND %p: exact geometry replay failed", target_);
        return false;
    }

    stowedGeometryAuditAt_ = GetTickCount64() + kStowedGeometryAuditIntervalMs;
    geometryUnresolvedRounds_ = 0;
    geometryCorrectionFights_ = 0;
    geometryCorrectionPending_ = false;
    geometryRestoreRetryAt_ = 0;
    indicatorRecoveryPending_ = false;
    indicatorRetryAt_ = 0;
    hoverPending_ = false;
    hoverStartedAt_ = 0;

    if (record.expanded) {
        expandedRect_ = expanded;
        placement_ = Placement::expanded;
        pinned_ = record.pinned;
        expandedWatch_.begin(false, NowSeconds(), kRevealGraceSeconds,
                             static_cast<double>(config_.collapseDwellMs) / 1000.0);
        expandedWatch_.setPinned(pinned_);
        indicator_.SetPinned(pinned_);
        pinControl_.SetPinned(pinned_);
        pinControl_.Update(VisibleFrame(target_, expandedRect_), info.rcWork,
                           edge_ == ledge::core::Edge::right, pinned_, pinned_,
                           indicator_.accentColor(), dpi,
                           config_.pinnedWindowOutline);
        if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
            Log(L"Update handoff expanded indicator refresh failed for %p", target_);
        }
    } else {
        placement_ = Placement::stowed;
        expandedRect_ = {};
        pinned_ = false;
        expandedWatch_.reset();
        indicator_.SetPinned(false);
        pinControl_.SetPinned(false);
        pinControl_.Hide();
        if (!ShowIndicator(stowedRect_, info.rcWork, dpi)) {
            Log(L"Update handoff stowed indicator refresh failed for %p", target_);
        }
    }
    Log(L"Replayed update handoff for HWND %p as %ls", target_,
        record.expanded ? L"expanded" : L"snapped");
    return true;
}

bool WindowController::ReplayPending() {
    if (IsStowed()) return false;
    const auto record = rescueStore_.load(UnixNow());
    if (!record.has_value()) return false;

    HWND target = reinterpret_cast<HWND>(static_cast<ULONG_PTR>(record->windowHandle));
    const auto identity = CheckRescueIdentity(target, *record);
    if (identity != RescueIdentityStatus::match) {
        Log(identity == RescueIdentityStatus::unavailable
                ? L"Rescue record identity could not be verified yet: %p"
                : L"Rescue record is waiting for the exact HWND/process identity: %p",
            target);
        return false;
    }

    RECT current{};
    if (!GetWindowRectChecked(target, current)) return false;
    const bool alreadyReachable = !IsIconic(target) && IsWindowVisible(target) &&
                                  IsReachableOnAnyMonitor(current);
    if (alreadyReachable) {
        if (!rescueStore_.remove(*record)) {
            Log(L"Rescue record cleanup failed for already reachable %p", target);
            return false;
        }
        RemoveDeadOwnerProperties(target);
        Log(L"Rescue record for %p was already reachable; removed without moving", target);
        return true;
    }

    const double widthValue = record->visibleFrame.size.width;
    const double heightValue = record->visibleFrame.size.height;
    if (!std::isfinite(widthValue) || !std::isfinite(heightValue) ||
        widthValue < 1.0 || heightValue < 1.0 ||
        widthValue > static_cast<double>(std::numeric_limits<int>::max()) ||
        heightValue > static_cast<double>(std::numeric_limits<int>::max())) {
        Log(L"Rescue record has invalid window size for %p", target);
        return false;
    }
    RECT destination{};
    const int width = static_cast<int>(std::lround(widthValue));
    const int height = static_cast<int>(std::lround(heightValue));
    if (!BuildRect(record->safeRestoreOrigin, width, height, destination)) {
        Log(L"Rescue record has invalid restore origin for %p", target);
        return false;
    }
    if (IsIconic(target)) {
        WINDOWPLACEMENT placement{sizeof(placement)};
        if (!GetWindowPlacement(target, &placement) ||
            placement.rcNormalPosition.right - placement.rcNormalPosition.left != width ||
            placement.rcNormalPosition.bottom - placement.rcNormalPosition.top != height) {
            Log(L"Rescue record size does not match the minimized HWND %p", target);
            return false;
        }
    } else if (current.right - current.left != width || current.bottom - current.top != height) {
        Log(L"Rescue record size does not match the HWND %p", target);
        return false;
    }
    if (!IsReachableOnAnyMonitor(destination)) {
        const HMONITOR monitor = MonitorFromRect(&destination, MONITOR_DEFAULTTONEAREST);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (!monitor || !GetMonitorInfoW(monitor, &info)) {
            Log(L"GetMonitorInfoW(rescue clamp) failed for %p: %lu", target, GetLastError());
            return false;
        }
        ClampRectToWork(destination, info.rcWork);
    }

    if (IsIconic(target)) {
        // WINDOWPLACEMENT::rcNormalPosition may use workspace coordinates for
        // ordinary top-level windows. Restore first, then use SetWindowPos,
        // whose screen-coordinate contract matches the rescue record.
        ShowWindow(target, SW_SHOWNOACTIVATE);
        if (IsIconic(target) || !IsWindowVisible(target)) {
            Log(L"ShowWindow(rescue restore) failed for %p", target);
            return false;
        }
    }
    {
        if (!IsWindowVisible(target)) {
            ShowWindow(target, SW_SHOWNOACTIVATE);
            if (!IsWindowVisible(target)) {
                Log(L"ShowWindow(rescue) failed for %p", target);
                return false;
            }
        }
        const int destinationWidth = destination.right - destination.left;
        const int destinationHeight = destination.bottom - destination.top;
        if (!SetWindowPos(target, nullptr, destination.left, destination.top,
                          destinationWidth, destinationHeight, kMoveFlags)) {
            Log(L"SetWindowPos(rescue) failed for %p: %lu", target, GetLastError());
            return false;
        }
        RECT verified{};
        if (!GetWindowRectChecked(target, verified) || !MatchesRect(verified, destination)) {
            Log(L"SetWindowPos(rescue) verification failed for %p", target);
            return false;
        }
    }

    if (!rescueStore_.remove(*record)) {
        Log(L"Rescue record cleanup failed after restoring %p", target);
        RemoveDeadOwnerProperties(target);
        return false;
    }
    RemoveDeadOwnerProperties(target);
    Log(L"Replayed rescue record for %p without activating it", target);
    return true;
}

}  // namespace ledge::native

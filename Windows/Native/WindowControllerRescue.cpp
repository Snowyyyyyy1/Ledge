// [INPUT]: WindowController.h state; helpers from WindowControllerSupport.h
// [OUTPUT]: WindowController methods for rescue-record persistence, rollback retries and restore-rect resolution
// [POS]: owns rescue rollback and cleanup retries; Stow and Replay also write rescueStore_ directly
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowControllerSupport.h"

namespace ledge::native {
using namespace controller_support;

bool WindowController::PersistCurrentRescue(const RECT& stowed, const RECT& display,
                                             const RECT& work, UINT dpi) {
    // Never let a later display/recovery write silently discard a rollback
    // whose durable state is still unresolved.
    if (rescueRollbackPending_.has_value() || rescueRollbackRemovalPending_) {
        Log(L"Rescue update deferred while rollback is pending for %p", target_);
        return false;
    }
    if (!target_ || targetProcessId_ == 0 || targetProcessCreationTime_ == 0 ||
        targetImagePath_.empty()) {
        return false;
    }
    auto record = BuildRescueRecord(
        target_, targetProcessId_, targetProcessCreationTime_, targetImagePath_, originalRect_,
        stowed, edge_, display, work, dpi);
    if (!record.has_value()) return false;
    const std::int64_t now = UnixNow();
    record->updatedAt = now;
    if (!rescueStore_.upsert(*record, now)) return false;
    rescueRecord_ = std::move(*record);
    rescueCleanupPending_ = false;
    return true;
}

bool WindowController::RestorePreviousRescue(
    const std::optional<ledge::core::RescueRecord>& previousRescue) {
    if (!previousRescue.has_value()) {
        const auto expectedCurrent = rescueRecord_;
        if (RemoveCurrentRescue()) {
            rescueRollbackRemovalPending_ = false;
            rescueRollbackRemovalExpected_.reset();
            rescueRollbackRetryAt_ = 0;
            return true;
        }
        rescueRollbackPending_.reset();
        rescueRollbackRemovalPending_ = true;
        rescueRollbackRemovalExpected_ = expectedCurrent;
        rescueRollbackRetryAt_ = GetTickCount64() + kRescueRollbackRetryDelayMs;
        Log(L"Rescue record removal rollback failed after a transition for %p; retry scheduled",
            target_);
        return false;
    }

    auto rollback = *previousRescue;
    const std::int64_t now = UnixNow();
    rollback.updatedAt = now;
    if (!rescueStore_.upsert(rollback, now)) {
        ScheduleRescueRollback(rollback);
        Log(L"Rescue record rollback failed after a transition for %p; retry scheduled",
            target_);
        return false;
    }
    rescueRecord_ = std::move(rollback);
    rescueRollbackPending_.reset();
    rescueRollbackRemovalPending_ = false;
    rescueRollbackRemovalExpected_.reset();
    rescueRollbackRetryAt_ = 0;
    return true;
}

void WindowController::ScheduleRescueRollback(const ledge::core::RescueRecord& record) {
    rescueRollbackPending_ = record;
    rescueRollbackPending_->updatedAt = UnixNow();
    rescueRollbackRemovalPending_ = false;
    rescueRollbackRemovalExpected_.reset();
    rescueRollbackRetryAt_ = GetTickCount64() + kRescueRollbackRetryDelayMs;
}

bool WindowController::RetryPendingRescueRollback() {
    if (!rescueRollbackPending_.has_value() && !rescueRollbackRemovalPending_) return true;
    if (!IsStowed() || !target_ || !IsWindow(target_) || targetProcessId_ == 0) {
        // The session no longer owns a usable HWND. Never replay an old
        // rollback payload against a later HWND reuse; the durable current
        // record, if any, remains the only recovery proof.
        Log(L"Dropping rescue rollback retry for an invalid target %p", target_);
        rescueRollbackPending_.reset();
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        return false;
    }

    // Removal rollback uses the currently durable record as its identity
    // proof. A missing in-memory record means the desired no-record state has
    // already been reached.
    if (rescueRollbackRemovalPending_ && !rescueRecord_.has_value()) {
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        return true;
    }
    const auto sameRemovalPayload = [](const ledge::core::RescueRecord& lhs,
                                       const ledge::core::RescueRecord& rhs) noexcept {
        const auto samePoint = [](const ledge::core::Point& a,
                                  const ledge::core::Point& b) noexcept {
            return a.x == b.x && a.y == b.y;
        };
        const auto sameRect = [&](const ledge::core::Rect& a,
                                  const ledge::core::Rect& b) noexcept {
            return samePoint(a.origin, b.origin) &&
                   a.size.width == b.size.width && a.size.height == b.size.height;
        };
        return lhs.windowHandle == rhs.windowHandle &&
               lhs.processId == rhs.processId &&
               lhs.processCreationTime == rhs.processCreationTime &&
               lhs.imagePath == rhs.imagePath &&
               sameRect(lhs.visibleFrame, rhs.visibleFrame) &&
               samePoint(lhs.safeRestoreOrigin, rhs.safeRestoreOrigin) &&
               sameRect(lhs.displayFrame, rhs.displayFrame) &&
               sameRect(lhs.workFrame, rhs.workFrame) &&
               sameRect(lhs.stowedFrame, rhs.stowedFrame) &&
               lhs.dpi == rhs.dpi && lhs.updatedAt == rhs.updatedAt;
    };
    if (rescueRollbackRemovalPending_ &&
        (!rescueRollbackRemovalExpected_.has_value() ||
         !sameRemovalPayload(*rescueRecord_, *rescueRollbackRemovalExpected_))) {
        Log(L"Dropping rescue removal rollback after durable payload changed for %p", target_);
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        return false;
    }
    const ledge::core::RescueRecord& identityRecord = rescueRollbackRemovalPending_
        ? *rescueRollbackRemovalExpected_ : *rescueRollbackPending_;
    const bool controllerIdentityMatches =
        identityRecord.windowHandle == reinterpret_cast<std::uint64_t>(target_) &&
        identityRecord.processId == targetProcessId_ &&
        identityRecord.processCreationTime == targetProcessCreationTime_ &&
        identityRecord.imagePath == targetImagePath_ &&
        GetPropW(target_, kStowedProperty) == Marker() &&
        GetPropW(target_, kStowedOwnerProperty) == OwnerMarker(GetCurrentProcessId()) &&
        GetPropW(target_, kStowedTokenProperty) == TokenMarker(sessionToken_);
    if (!controllerIdentityMatches) {
        Log(L"Dropping rescue rollback retry after target identity changed for %p", target_);
        rescueRollbackPending_.reset();
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        return false;
    }

    RescueIdentityStatus identity = RescueIdentityStatus::unavailable;
    try {
        identity = CheckRescueIdentity(target_, identityRecord);
    } catch (...) {
        identity = RescueIdentityStatus::unavailable;
    }
    if (identity == RescueIdentityStatus::unavailable) {
        Log(L"Rescue rollback identity is unavailable for %p; retry remains pending", target_);
        return false;
    }
    if (identity == RescueIdentityStatus::mismatch) {
        Log(L"Dropping rescue rollback retry after exact identity mismatch for %p", target_);
        rescueRollbackPending_.reset();
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        return false;
    }

    const ULONGLONG now = GetTickCount64();
    if (rescueRollbackRetryAt_ != 0 && now < rescueRollbackRetryAt_) return false;

    if (rescueRollbackRemovalPending_) {
        if (!RemoveCurrentRescue()) {
            rescueRollbackRetryAt_ = now + kRescueRollbackRetryDelayMs;
            return false;
        }
        rescueRollbackRemovalPending_ = false;
        rescueRollbackRemovalExpected_.reset();
        rescueRollbackRetryAt_ = 0;
        Log(L"Rescue record removal rollback retry succeeded for %p", target_);
        return true;
    }

    auto rollback = *rescueRollbackPending_;
    const std::int64_t timestamp = UnixNow();
    rollback.updatedAt = timestamp;
    if (!rescueStore_.upsert(rollback, timestamp)) {
        rescueRollbackRetryAt_ = now + kRescueRollbackRetryDelayMs;
        return false;
    }
    rescueRecord_ = std::move(rollback);
    rescueRollbackPending_.reset();
    rescueRollbackRemovalPending_ = false;
    rescueRollbackRemovalExpected_.reset();
    rescueRollbackRetryAt_ = 0;
    Log(L"Rescue record rollback retry succeeded for %p", target_);
    return true;
}

bool WindowController::RemoveCurrentRescue() {
    if (!rescueRecord_.has_value()) return true;
    if (!rescueStore_.remove(*rescueRecord_)) {
        Log(L"Rescue record cleanup failed for %p", target_);
        return false;
    }
    rescueRecord_.reset();
    return true;
}

bool WindowController::RetryPendingCleanup() {
    if (!rescueCleanupPending_) return true;
    if (!target_ || !IsWindow(target_) || sessionToken_ == 0 || targetProcessId_ == 0) {
        // A destroyed target cannot safely have HWND properties removed. Keep
        // the rescue record for the replay path, but let the coordinator drop
        // this inert runtime entry.
        return false;
    }

    const HANDLE marker = GetPropW(target_, kStowedProperty);
    const HANDLE owner = GetPropW(target_, kStowedOwnerProperty);
    const HANDLE token = GetPropW(target_, kStowedTokenProperty);
    if ((marker && marker != Marker()) ||
        (owner && owner != OwnerMarker(GetCurrentProcessId())) ||
        (token && token != TokenMarker(sessionToken_))) {
        Log(L"Refusing cleanup of a changed HWND identity for %p", target_);
        return false;
    }
    if (!RemoveStowProperties(target_)) return false;
    if (!RemoveCurrentRescue()) return false;

    ClearStowedState(true);
    return !rescueCleanupPending_ && target_ == nullptr;
}

bool WindowController::DiscardUnreplayableRescueForMaintenance() {
    const auto result = rescueStore_.read();
    if (result.status == ledge::core::RescueReadStatus::missing ||
        (result.status == ledge::core::RescueReadStatus::valid && result.records.empty())) {
        return true;
    }
    if (result.status != ledge::core::RescueReadStatus::valid || result.records.size() != 1) {
        return false;
    }
    const auto& record = result.records.front();
    const HWND target = reinterpret_cast<HWND>(static_cast<ULONG_PTR>(record.windowHandle));
    if (CheckRescueIdentity(target, record) != RescueIdentityStatus::mismatch) return false;
    if (!rescueStore_.remove(record)) {
        Log(L"Could not discard an unreplayable rescue record during maintenance");
        return false;
    }
    Log(L"Discarded maintenance rescue record with an exact identity mismatch");
    return true;
}

bool WindowController::DiscardUnreplayableRescue() {
    const auto record = rescueStore_.load(UnixNow());
    if (!record.has_value()) return true;
    const HWND target = reinterpret_cast<HWND>(static_cast<ULONG_PTR>(record->windowHandle));
    const auto identity = CheckRescueIdentity(target, *record);
    if (identity != RescueIdentityStatus::mismatch) return false;
    if (!rescueStore_.remove(*record)) {
        Log(L"Could not discard an unreplayable rescue record");
        return false;
    }
    Log(L"Discarded rescue record that no longer matches an exact HWND identity");
    return true;
}

HMONITOR WindowController::AcceptedStowedMonitor() const {
    if (rescueRecord_.has_value()) {
        MonitorBoundsSearch search{rescueRecord_->displayFrame, nullptr};
        EnumDisplayMonitors(nullptr, nullptr, &FindMonitorWithBounds,
                            reinterpret_cast<LPARAM>(&search));
        if (search.match != nullptr) return search.match;
    }

    if (IsValidRect(stowedRect_)) {
        const HMONITOR monitor = MonitorFromRect(&stowedRect_, MONITOR_DEFAULTTONEAREST);
        if (monitor != nullptr) return monitor;
    }
    if (IsValidRect(originalRect_)) {
        return MonitorFromRect(&originalRect_, MONITOR_DEFAULTTONEAREST);
    }
    return nullptr;
}

bool WindowController::ResolveRestoreRect(RECT& rect) const {
    rect = originalRect_;
    if (IsReachableOnAnyMonitor(rect)) return true;

    HMONITOR monitor = AcceptedStowedMonitor();
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!monitor || !GetMonitorInfoW(monitor, &info)) return false;

    const LONG width = rect.right - rect.left;
    const LONG height = rect.bottom - rect.top;
    const LONG maxLeft = info.rcWork.right - width > info.rcWork.left
        ? info.rcWork.right - width : info.rcWork.left;
    const LONG maxTop = info.rcWork.bottom - height > info.rcWork.top
        ? info.rcWork.bottom - height : info.rcWork.top;
    if (rect.left < info.rcWork.left) rect.left = info.rcWork.left;
    else if (rect.left > maxLeft) rect.left = maxLeft;
    if (rect.top < info.rcWork.top) rect.top = info.rcWork.top;
    else if (rect.top > maxTop) rect.top = maxTop;
    rect.right = rect.left + width;
    rect.bottom = rect.top + height;
    return true;
}

}  // namespace ledge::native

#pragma once

// [INPUT]: Win32, ledge::core geometry, WindowController.h
// [OUTPUT]: controller_support constants and free helpers (rect math, stow properties, process identity, monitor search)
// [POS]: private to the WindowController*.cpp split; no other translation unit includes it
// [PROTOCOL]: Update this header on change, then check Native/README.md

#include "WindowController.h"

#include "Log.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cwchar>
#include <dwmapi.h>
#include <limits>
#include <shellapi.h>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "ledge/core.hpp"

namespace ledge::native::controller_support {
inline constexpr UINT kMoveFlags = SWP_NOACTIVATE | SWP_NOZORDER;
inline constexpr wchar_t kStowedProperty[] = L"Ledge.Native.Stowed";
inline constexpr wchar_t kStowedOwnerProperty[] = L"Ledge.Native.StowedOwnerPid";
inline constexpr wchar_t kStowedOwnerStartProperty[] = L"Ledge.Native.StowedOwnerStart";
inline constexpr wchar_t kStowedTokenProperty[] = L"Ledge.Native.StowedToken";
inline constexpr double kRevealGraceSeconds = 2.5;
inline constexpr LONG kResizeOriginTolerance = 4;
inline constexpr LONG kResizeEdgeTolerance = 40;
inline constexpr LONG kMonitorSeamTolerancePx = 1;
inline constexpr LONG kMinimumDragDistance = 5;
inline constexpr ULONGLONG kIndicatorRetryDelayMs = 250;
// First identity repair retry after one indicator beat, then double up to 4 s.
constexpr ULONGLONG IdentityRepairRetryDelay(int attempt) noexcept {
    return kIndicatorRetryDelayMs << (attempt < 4 ? attempt : 4);
}
inline constexpr ULONGLONG kRescueRollbackRetryDelayMs = 1000;
inline constexpr ULONGLONG kTransientPopupGraceMs = 1000;
inline constexpr ULONGLONG kStowedGeometryAuditIntervalMs = 250;
inline constexpr int kMinimumGeometryCorrectionFights = 2;
inline constexpr int kMaximumGeometryUnresolvedRounds = 3;
inline constexpr ULONGLONG kGeometryRestoreRetryDelayMs = 1000;
inline constexpr ULONGLONG kUserMoveWatchdogMs = 5000;
inline constexpr ULONGLONG kAuthoredMoveEventGraceMs = 350;
inline constexpr int kMaxMinimizedExpandRetries = 5;
inline constexpr int kMaxMinimizedPlacementRetries = 3;
inline constexpr ULONGLONG kMinimizedPlacementRetryDelayMs = 40;
inline constexpr ULONGLONG kFocusReturnInitialDelayMs = 180;
inline constexpr ULONGLONG kFocusReturnRetryDelayMs = 40;
inline constexpr int kMaxFocusReturnRetries = 6;
inline constexpr LONG kMinimumVisibleFocusPixels = 8;
inline constexpr wchar_t kMessageWindowClass[] = L"LedgeNativeMessageWindow";
inline constexpr wchar_t kIndicatorWindowClass[] = L"LedgeNativeEdgeIndicator";
inline constexpr wchar_t kPinControlWindowClass[] = L"LedgeNativePinControl";

struct SharedWorkAreaSeamContext {
    HMONITOR currentMonitor = nullptr;
    RECT currentMonitorBounds{};
    ledge::core::Edge edge = ledge::core::Edge::left;
    bool shared = false;
};

inline bool IntervalsOverlap(LONG firstStart, LONG firstEnd,
                      LONG secondStart, LONG secondEnd) noexcept {
    return std::max(firstStart, secondStart) < std::min(firstEnd, secondEnd);
}

inline BOOL CALLBACK FindSharedWorkAreaSeam(HMONITOR monitor, HDC, LPRECT, LPARAM parameter) {
    auto* context = reinterpret_cast<SharedWorkAreaSeamContext*>(parameter);
    if (!context || monitor == context->currentMonitor) return TRUE;

    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) return TRUE;
    // A monitor seam is defined by physical monitor bounds, not work areas.
    // Work areas may end at different taskbar positions or DPI-scaled
    // coordinates and would incorrectly turn an internal seam into an edge.
    const RECT other = info.rcMonitor;
    const RECT current = context->currentMonitorBounds;

    switch (context->edge) {
        case ledge::core::Edge::left:
            context->shared = std::abs(other.right - current.left) <= kMonitorSeamTolerancePx &&
                IntervalsOverlap(current.top, current.bottom, other.top, other.bottom);
            break;
        case ledge::core::Edge::right:
            context->shared = std::abs(other.left - current.right) <= kMonitorSeamTolerancePx &&
                IntervalsOverlap(current.top, current.bottom, other.top, other.bottom);
            break;
    }
    return context->shared ? FALSE : TRUE;
}

inline bool IsSharedWorkAreaSeam(HMONITOR monitor, const RECT& monitorBounds,
                          ledge::core::Edge edge) {
    SharedWorkAreaSeamContext context{monitor, monitorBounds, edge, false};
    EnumDisplayMonitors(nullptr, nullptr, &FindSharedWorkAreaSeam,
                        reinterpret_cast<LPARAM>(&context));
    return context.shared;
}

inline int LogicalPointsToPixels(double points, UINT dpi) noexcept {
    const double clamped = std::clamp(points, 0.0, 100.0);
    const UINT effectiveDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    return std::max(0, static_cast<int>(std::lround(
        clamped * static_cast<double>(effectiveDpi) /
        static_cast<double>(USER_DEFAULT_SCREEN_DPI))));
}

inline HWND TopLevelWindow(HWND window) noexcept {
    if (!window) return nullptr;
    const HWND root = GetAncestor(window, GA_ROOT);
    return root ? root : window;
}

inline double NowSeconds() noexcept {
    static const LONGLONG frequency = [] {
        LARGE_INTEGER value{};
        return QueryPerformanceFrequency(&value) && value.QuadPart > 0
            ? value.QuadPart : 1LL;
    }();
    LARGE_INTEGER counter{};
    if (QueryPerformanceCounter(&counter)) {
        return static_cast<double>(counter.QuadPart) /
               static_cast<double>(frequency);
    }
    return static_cast<double>(GetTickCount64()) / 1000.0;
}

inline HANDLE OwnerMarker(DWORD processId) noexcept {
    return reinterpret_cast<HANDLE>(static_cast<ULONG_PTR>(processId));
}

inline HANDLE TokenMarker(ULONG_PTR token) noexcept {
    return reinterpret_cast<HANDLE>(token);
}

inline HANDLE OwnerStartMarker(ULONGLONG startTime) noexcept {
    return reinterpret_cast<HANDLE>(static_cast<ULONG_PTR>(startTime));
}

inline bool BuildRect(ledge::core::Point origin, int width, int height, RECT& rect) noexcept {
    if (width <= 0 || height <= 0) return false;
    const double left = std::round(origin.x);
    const double top = std::round(origin.y);
    const double right = left + static_cast<double>(width);
    const double bottom = top + static_cast<double>(height);
    const double minimum = static_cast<double>(std::numeric_limits<LONG>::min());
    const double maximum = static_cast<double>(std::numeric_limits<LONG>::max());
    const auto inRange = [=](double value) noexcept {
        return std::isfinite(value) && value >= minimum && value <= maximum;
    };
    if (!inRange(left) || !inRange(top) || !inRange(right) || !inRange(bottom)) return false;
    rect = {static_cast<LONG>(left), static_cast<LONG>(top),
            static_cast<LONG>(right), static_cast<LONG>(bottom)};
    return rect.right > rect.left && rect.bottom > rect.top;
}

inline ledge::core::Rect ToCoreRect(const RECT& rect) noexcept {
    return {
        {static_cast<double>(rect.left), static_cast<double>(rect.top)},
        {static_cast<double>(rect.right - rect.left), static_cast<double>(rect.bottom - rect.top)}
    };
}

inline bool CoreRectIsValid(const ledge::core::Rect& rect) noexcept {
    return std::isfinite(rect.origin.x) && std::isfinite(rect.origin.y) &&
           std::isfinite(rect.size.width) && std::isfinite(rect.size.height) &&
           rect.size.width > 0.0 && rect.size.height > 0.0 &&
           rect.maxX() > rect.minX() && rect.maxY() > rect.minY();
}

inline bool RectFromCore(const ledge::core::Rect& value, RECT& rect) noexcept {
    if (!CoreRectIsValid(value)) return false;
    const double left = std::round(value.minX());
    const double top = std::round(value.minY());
    const double right = std::round(value.maxX());
    const double bottom = std::round(value.maxY());
    const double minimum = static_cast<double>(std::numeric_limits<LONG>::min());
    const double maximum = static_cast<double>(std::numeric_limits<LONG>::max());
    const auto inRange = [=](double coordinate) noexcept {
        return std::isfinite(coordinate) && coordinate >= minimum && coordinate <= maximum;
    };
    if (!inRange(left) || !inRange(top) || !inRange(right) || !inRange(bottom) ||
        right <= left || bottom <= top) {
        return false;
    }
    rect = {static_cast<LONG>(left), static_cast<LONG>(top),
            static_cast<LONG>(right), static_cast<LONG>(bottom)};
    return rect.right > rect.left && rect.bottom > rect.top;
}

inline bool RectMatchesCoreBounds(const RECT& actual, const ledge::core::Rect& expected) noexcept {
    return static_cast<double>(actual.left) == expected.minX() &&
           static_cast<double>(actual.top) == expected.minY() &&
           static_cast<double>(actual.right) == expected.maxX() &&
           static_cast<double>(actual.bottom) == expected.maxY();
}

struct MonitorBoundsSearch {
    ledge::core::Rect expected{};
    HMONITOR match = nullptr;
};

inline BOOL CALLBACK FindMonitorWithBounds(HMONITOR monitor, HDC, LPRECT, LPARAM parameter) {
    auto* search = reinterpret_cast<MonitorBoundsSearch*>(parameter);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (search && GetMonitorInfoW(monitor, &info) &&
        RectMatchesCoreBounds(info.rcMonitor, search->expected)) {
        search->match = monitor;
        return FALSE;
    }
    return TRUE;
}

inline bool ClassIs(HWND window, const wchar_t* expected) {
    wchar_t name[128]{};
    GetClassNameW(window, name, static_cast<int>(sizeof(name) / sizeof(name[0])));
    return wcscmp(name, expected) == 0;
}

inline bool IsValidRect(const RECT& rect) noexcept;

inline bool EqualsExecutableName(const std::string& path, const char* expected) noexcept {
    const std::size_t separator = path.find_last_of("\\/");
    const std::string_view basename = separator == std::string::npos
        ? std::string_view(path)
        : std::string_view(path).substr(separator + 1);
    const std::string_view expectedView(expected);
    if (basename.size() != expectedView.size()) return false;
    return std::equal(basename.begin(), basename.end(), expectedView.begin(),
                      [](char lhs, char rhs) {
                          return std::tolower(static_cast<unsigned char>(lhs)) ==
                                 std::tolower(static_cast<unsigned char>(rhs));
                      });
}

inline bool HasVisibleMonitorIntersection(const RECT& frame) noexcept {
    if (!IsValidRect(frame)) return false;
    struct Search {
        RECT frame{};
        bool visible = false;
    } search{frame, false};

    const auto callback = [](HMONITOR monitor, HDC, LPRECT, LPARAM parameter) -> BOOL {
        auto& search = *reinterpret_cast<Search*>(parameter);
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        RECT intersection{};
        if (GetMonitorInfoW(monitor, &info) &&
            IntersectRect(&intersection, &search.frame, &info.rcMonitor)) {
            const LONG width = std::min<LONG>(
                search.frame.right - search.frame.left, kMinimumVisibleFocusPixels);
            const LONG height = std::min<LONG>(
                search.frame.bottom - search.frame.top, kMinimumVisibleFocusPixels);
            search.visible = intersection.right - intersection.left >= width &&
                             intersection.bottom - intersection.top >= height;
        }
        return search.visible ? FALSE : TRUE;
    };

    EnumDisplayMonitors(nullptr, nullptr, callback, reinterpret_cast<LPARAM>(&search));
    return search.visible;
}

inline bool MatchesRect(const RECT& actual, const RECT& expected) noexcept {
    return ledge::core::isLanded(ToCoreRect(actual), ToCoreRect(expected)) &&
           actual.right - actual.left == expected.right - expected.left &&
           actual.bottom - actual.top == expected.bottom - expected.top;
}

inline bool IsRectAtLeastAsLarge(const RECT& frame, const RECT& bounds) noexcept {
    return frame.left <= bounds.left && frame.top <= bounds.top &&
           frame.right >= bounds.right && frame.bottom >= bounds.bottom;
}

inline bool IsValidRect(const RECT& rect) noexcept {
    return rect.right > rect.left && rect.bottom > rect.top;
}

inline bool BuildAcceptedPhysicalRect(const RECT& original, const RECT& observed,
                               RECT& candidate) noexcept {
    candidate = original;
    if (!IsValidRect(original) || !IsValidRect(observed)) return false;

    const long long width64 = static_cast<long long>(observed.right) - observed.left;
    const long long height64 = static_cast<long long>(observed.bottom) - observed.top;
    if (width64 <= 0 || height64 <= 0 || width64 > INT_MAX || height64 > INT_MAX) {
        return false;
    }

    RECT resized{};
    if (!BuildRect({static_cast<double>(original.left),
                    static_cast<double>(original.top)},
                   static_cast<int>(width64), static_cast<int>(height64), resized)) {
        return false;
    }
    candidate = resized;
    return true;
}

inline bool CloseEnough(LONG first, LONG second, LONG tolerance) noexcept {
    return std::abs(first - second) <= tolerance;
}

inline bool HasStableResizeAnchor(const RECT& start, const RECT& current) noexcept {
    // A border resize can move the top-left origin when the left or top border
    // is dragged. At least one opposing edge normally remains fixed. This
    // keeps that operation in the managed state instead of treating it as a
    // drag-away gesture.
    return CloseEnough(current.left, start.left, kResizeOriginTolerance) ||
           CloseEnough(current.top, start.top, kResizeOriginTolerance) ||
           CloseEnough(current.right, start.right, kResizeOriginTolerance) ||
           CloseEnough(current.bottom, start.bottom, kResizeOriginTolerance);
}

inline bool IsNearManagedEdge(const RECT& frame, const RECT& workArea,
                       ledge::core::Edge edge) noexcept {
    if (edge == ledge::core::Edge::left) {
        return frame.right <= workArea.left + kResizeEdgeTolerance;
    }
    return frame.left >= workArea.right - kResizeEdgeTolerance;
}

inline bool RemoveStowProperties(HWND target) noexcept {
    if (!target) return true;
    constexpr const wchar_t* properties[] = {
        kStowedProperty,
        kStowedOwnerProperty,
        kStowedOwnerStartProperty,
        kStowedTokenProperty,
    };
    bool removed = true;
    for (const wchar_t* property : properties) {
        if (GetPropW(target, property) == nullptr) continue;
        if (RemovePropW(target, property) == nullptr && GetPropW(target, property) != nullptr) {
            removed = false;
        }
    }
    for (const wchar_t* property : properties) {
        if (GetPropW(target, property) != nullptr) removed = false;
    }
    return removed;
}

inline bool RestoreStowProperties(HWND target, HANDLE marker, DWORD ownerProcessId,
                           ULONG_PTR sessionToken, HANDLE ownerStart) noexcept {
    if (!target || !marker || ownerProcessId == 0 || sessionToken == 0) return false;
    bool restored = SetPropW(target, kStowedProperty, marker) != FALSE;
    restored = SetPropW(target, kStowedOwnerProperty, OwnerMarker(ownerProcessId)) != FALSE && restored;
    restored = SetPropW(target, kStowedTokenProperty, TokenMarker(sessionToken)) != FALSE && restored;
    if (ownerStart != nullptr) {
        restored = SetPropW(target, kStowedOwnerStartProperty, ownerStart) != FALSE && restored;
    }
    return restored && GetPropW(target, kStowedProperty) == marker &&
           GetPropW(target, kStowedOwnerProperty) == OwnerMarker(ownerProcessId) &&
           GetPropW(target, kStowedTokenProperty) == TokenMarker(sessionToken);
}

inline bool IsProcessAlive(DWORD processId) noexcept {
    if (processId == 0) return false;
    HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, processId);
    if (!process) return GetLastError() == ERROR_ACCESS_DENIED;
    const DWORD result = WaitForSingleObject(process, 0);
    CloseHandle(process);
    return result == WAIT_TIMEOUT;
}

inline std::optional<ULONGLONG> ProcessStartTime(DWORD processId) noexcept {
    if (processId == 0) return std::nullopt;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (!process) return std::nullopt;
    FILETIME creation{}, exit{}, kernel{}, user{};
    const bool success = GetProcessTimes(process, &creation, &exit, &kernel, &user) != FALSE;
    CloseHandle(process);
    if (!success) return std::nullopt;
    return (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) |
           static_cast<ULONGLONG>(creation.dwLowDateTime);
}

inline std::optional<std::string> ProcessImagePath(DWORD processId) {
    if (processId == 0) return std::nullopt;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (!process) return std::nullopt;

    std::wstring path(1024, L'\0');
    DWORD length = static_cast<DWORD>(path.size());
    while (!QueryFullProcessImageNameW(process, 0, path.data(), &length)) {
        if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || path.size() >= 32768) {
            CloseHandle(process);
            return std::nullopt;
        }
        path.resize(path.size() * 2);
        length = static_cast<DWORD>(path.size());
    }
    CloseHandle(process);
    path.resize(length);
    if (path.empty()) return std::nullopt;

    const int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path.data(),
                                          static_cast<int>(path.size()), nullptr, 0, nullptr, nullptr);
    if (bytes <= 0) return std::nullopt;
    std::string utf8(static_cast<std::size_t>(bytes), '\0');
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, path.data(),
                            static_cast<int>(path.size()), utf8.data(), bytes,
                            nullptr, nullptr) != bytes) {
        return std::nullopt;
    }
    return utf8;
}

inline std::int64_t UnixNow() noexcept {
    const auto now = std::chrono::system_clock::now().time_since_epoch();
    return std::chrono::duration_cast<std::chrono::seconds>(now).count();
}

// Windows Snap resizes a window dropped on a screen edge before MOVESIZEEND
// reaches Ledge, so the frame then is the snapped half, not the user's window.
// The placement keeps the pre-snap rectangle in workspace coordinates.
inline std::optional<RECT> PreSnapFrame(HWND target) {
    using IsWindowArrangedProc = BOOL(WINAPI*)(HWND);
    static const auto isWindowArranged = reinterpret_cast<IsWindowArrangedProc>(
        GetProcAddress(GetModuleHandleW(L"user32.dll"), "IsWindowArranged"));
    if (!isWindowArranged || !isWindowArranged(target)) return std::nullopt;
    WINDOWPLACEMENT placement{sizeof(placement)};
    if (!GetWindowPlacement(target, &placement)) return std::nullopt;
    RECT frame = placement.rcNormalPosition;
    if ((GetWindowLongPtrW(target, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) == 0) {
        MONITORINFO primary{};
        primary.cbSize = sizeof(primary);
        if (!GetMonitorInfoW(MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY), &primary)) {
            return std::nullopt;
        }
        OffsetRect(&frame, primary.rcWork.left, primary.rcWork.top);
    }
    if (frame.right <= frame.left || frame.bottom <= frame.top) return std::nullopt;
    return frame;
}

inline std::optional<ledge::core::RescueRecord> BuildRescueRecord(
    HWND target, DWORD processId, ULONGLONG processCreationTime, std::string imagePath,
    const RECT& original, const RECT& stowed, ledge::core::Edge edge,
    const RECT& display, const RECT& work, UINT dpi) {
    const auto visibleFrame = ToCoreRect(original);
    const auto workFrame = ToCoreRect(work);
    const auto safeOrigin = ledge::core::expandedOrigin(edge, visibleFrame, workFrame);
    ledge::core::RescueRecord record;
    record.windowHandle = reinterpret_cast<std::uint64_t>(target);
    record.processId = processId;
    record.processCreationTime = processCreationTime;
    record.imagePath = std::move(imagePath);
    record.visibleFrame = visibleFrame;
    record.safeRestoreOrigin = safeOrigin;
    record.displayFrame = ToCoreRect(display);
    record.workFrame = workFrame;
    record.stowedFrame = ToCoreRect(stowed);
    record.dpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    return record;
}

struct ReachabilitySearch {
    RECT frame{};
    bool reachable = false;
};

inline BOOL CALLBACK ReachabilityMonitorCallback(HMONITOR monitor, HDC, LPRECT, LPARAM parameter) {
    auto& search = *reinterpret_cast<ReachabilitySearch*>(parameter);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (GetMonitorInfoW(monitor, &info)) {
        const auto visible = ToCoreRect(info.rcWork);
        search.reachable = ledge::core::isReachable(
            ToCoreRect(search.frame), &visible, 1);
    }
    return search.reachable ? FALSE : TRUE;
}

inline bool IsReachableOnAnyMonitor(const RECT& frame) {
    ReachabilitySearch search{frame, false};
    EnumDisplayMonitors(nullptr, nullptr, &ReachabilityMonitorCallback,
                        reinterpret_cast<LPARAM>(&search));
    return search.reachable;
}

struct PlacementSearch {
    RECT frame{};
    bool placedOnScreen = false;
};

inline BOOL CALLBACK PlacedOnScreenMonitorCallback(HMONITOR monitor, HDC, LPRECT,
                                            LPARAM parameter) {
    auto& search = *reinterpret_cast<PlacementSearch*>(parameter);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    RECT intersection{};
    if (!GetMonitorInfoW(monitor, &info) ||
        !IntersectRect(&intersection, &search.frame, &info.rcMonitor)) {
        return TRUE;
    }

    const double frameWidth = static_cast<double>(search.frame.right - search.frame.left);
    const double frameHeight = static_cast<double>(search.frame.bottom - search.frame.top);
    const double overlapWidth = static_cast<double>(intersection.right - intersection.left);
    const double overlapHeight = static_cast<double>(intersection.bottom - intersection.top);
    const double frameArea = frameWidth * frameHeight;
    const double overlapArea = overlapWidth * overlapHeight;
    // Match macOS SnapGeometry.placedOnScreenRatio: a window is considered
    // externally placed only when at least half of its area is on a physical
    // display. This is deliberately separate from IsReachableOnAnyMonitor,
    // whose smaller operational threshold is only a rescue-safety check.
    search.placedOnScreen = frameArea > 0.0 && overlapArea / frameArea >= 0.5;
    return search.placedOnScreen ? FALSE : TRUE;
}

inline bool IsPlacedOnScreenOnAnyMonitor(const RECT& frame) {
    if (!IsValidRect(frame)) return false;
    PlacementSearch search{frame, false};
    EnumDisplayMonitors(nullptr, nullptr, &PlacedOnScreenMonitorCallback,
                        reinterpret_cast<LPARAM>(&search));
    return search.placedOnScreen;
}

enum class RescueIdentityStatus {
    match,
    mismatch,
    unavailable,
};

inline void ClampRectToWork(RECT& rect, const RECT& work) noexcept {
    const LONG width = rect.right - rect.left;
    const LONG height = rect.bottom - rect.top;
    const LONG maxLeft = std::max(work.left, work.right - width);
    const LONG maxTop = std::max(work.top, work.bottom - height);
    rect.left = std::clamp(rect.left, work.left, maxLeft);
    rect.top = std::clamp(rect.top, work.top, maxTop);
    rect.right = rect.left + width;
    rect.bottom = rect.top + height;
}

inline RescueIdentityStatus CheckRescueIdentity(
    HWND target, const ledge::core::RescueRecord& record) {
    if (!target || !IsWindow(target) ||
        reinterpret_cast<std::uint64_t>(target) != record.windowHandle) {
        return RescueIdentityStatus::mismatch;
    }
    // A HWND can be reused by the same process. The window property survives
    // an owner-process crash but disappears when the original HWND is
    // destroyed, so it is the extra continuity proof the rescue record needs.
    if (GetPropW(target, kStowedProperty) == nullptr) {
        return RescueIdentityStatus::mismatch;
    }
    DWORD processId = 0;
    if (GetWindowThreadProcessId(target, &processId) == 0 || processId != record.processId) {
        return RescueIdentityStatus::mismatch;
    }
    const auto startTime = ProcessStartTime(processId);
    const auto imagePath = ProcessImagePath(processId);
    if (!startTime.has_value() || !imagePath.has_value()) {
        return RescueIdentityStatus::unavailable;
    }
    return *startTime == record.processCreationTime && *imagePath == record.imagePath
        ? RescueIdentityStatus::match
        : RescueIdentityStatus::mismatch;
}

inline void RemoveDeadOwnerProperties(HWND target) {
    const HANDLE ownerProperty = GetPropW(target, kStowedOwnerProperty);
    if (!ownerProperty) return;
    const DWORD ownerProcessId = static_cast<DWORD>(reinterpret_cast<ULONG_PTR>(ownerProperty));
    const auto currentStart = ProcessStartTime(ownerProcessId);
    const HANDLE ownerStartProperty = GetPropW(target, kStowedOwnerStartProperty);
    bool ownerLive = false;
    if (currentStart.has_value() && ownerStartProperty != nullptr) {
        ownerLive = OwnerStartMarker(*currentStart) == ownerStartProperty;
    } else {
        ownerLive = IsProcessAlive(ownerProcessId);
    }
    if (ownerLive) return;
    if (!RemoveStowProperties(target)) {
        Log(L"Could not remove stale dead-owner properties from %p", target);
    }
}

struct FocusSearch {
    HWND excluded = nullptr;
    HWND ownMessageWindow = nullptr;
    HWND indicator = nullptr;
    DWORD preferredProcessId = 0;
    std::vector<HWND> preferredCandidates;
    std::vector<HWND> candidates;
};

// GetWindowRect includes the invisible resize borders of Windows 10/11, which
// leave a ~7 px gap at 100% on the left, right and bottom. Anything drawn
// flush with the window (the pin tab, the pinned ring) uses the DWM frame.
// `windowRect` may be a destination the window is about to reach, so the
// current insets are applied to it rather than returning the DWM rect itself.
inline RECT VisibleFrame(HWND window, const RECT& windowRect) noexcept {
    RECT actual{};
    RECT visible{};
    if (GetWindowRect(window, &actual) == FALSE ||
        FAILED(DwmGetWindowAttribute(window, DWMWA_EXTENDED_FRAME_BOUNDS, &visible, sizeof(visible)))) {
        return windowRect;
    }
    const LONG left = visible.left - actual.left;
    const LONG top = visible.top - actual.top;
    const LONG right = actual.right - visible.right;
    const LONG bottom = actual.bottom - visible.bottom;
    // A maximized or borderless window can report odd bounds; keep the raw rect.
    if (std::min({left, top, right, bottom}) < 0 || std::max({left, top, right, bottom}) > 64) {
        return windowRect;
    }
    return {windowRect.left + left, windowRect.top + top,
            windowRect.right - right, windowRect.bottom - bottom};
}
}  // namespace ledge::native::controller_support

#include "EdgeIndicator.h"

#include "Log.h"

#include "ledge/icon_tint.hpp"

#include <shellapi.h>
#include <windowsx.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cwchar>
#include <deque>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace ledge::native {
namespace {
constexpr wchar_t kClassName[] = L"LedgeNativeEdgeIndicator";
constexpr wchar_t kInstanceProperty[] = L"LedgeNativeEdgeIndicator.Instance";
// Keep a persistent edge rail and an optional rounded app icon. The transparent
// host retains target-height geometry for safe stack reflow.
constexpr int kDefaultIconSize = 32;
constexpr COLORREF kTransparentKey = RGB(255, 0, 255);
constexpr double kAppearanceDurationSeconds = 0.14;

// macOS caches IconTint by bundle identifier. For arbitrary Windows desktop
// apps, the canonical executable path is the closest stable App identity.
// Cache the tint seed, not the resolved COLORREF: the latter must be recomputed
// when Windows changes between light and dark appearance.
constexpr std::size_t kMaxIconTintCacheEntries = 64;
std::unordered_map<std::wstring, std::optional<ledge::core::IconTint>> g_iconTintCache;
std::deque<std::wstring> g_iconTintCacheOrder;

// Shared dark-mode cache invalidated on WM_SETTINGCHANGE ("ImmersiveColorSet").
bool g_darkAppearanceCached = false;
bool g_darkAppearanceValue = false;

bool QuerySystemDarkAppearanceRegistry() noexcept {
    DWORD value = 1;
    DWORD size = sizeof(value);
    if (RegGetValueW(HKEY_CURRENT_USER,
                     L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size) != ERROR_SUCCESS) {
        return false;
    }
    return value == 0;
}

LONG ScaleLogical(LONG value, UINT dpi) noexcept {
    const UINT effectiveDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    return MulDiv(value, static_cast<int>(effectiveDpi), USER_DEFAULT_SCREEN_DPI);
}

// Shared by painting and hit testing: hiding the icon must not hide the rail.
RECT EdgeRailRect(RECT bounds, bool rightEdge, LONG logicalWidth, UINT dpi) noexcept {
    const LONG width = bounds.right - bounds.left;
    if (width <= 0 || bounds.bottom <= bounds.top) return {};
    const LONG railWidth = std::clamp<LONG>(ScaleLogical(logicalWidth, dpi), 1L, width);
    if (rightEdge) bounds.left = bounds.right - railWidth;
    else bounds.right = bounds.left + railWidth;
    return bounds;
}

LONG ClampCoordinate(LONG value, LONG minimum, LONG maximum) noexcept {
    if (maximum < minimum) return minimum;
    return std::max(minimum, std::min(value, maximum));
}

bool PointInRoundedRect(const RECT& rect, POINT point, LONG radius) noexcept {
    if (point.x < rect.left || point.x >= rect.right ||
        point.y < rect.top || point.y >= rect.bottom) return false;
    const LONG width = rect.right - rect.left;
    const LONG height = rect.bottom - rect.top;
    const LONG r = std::clamp(radius, 0L, std::min(width, height) / 2);
    if (r == 0 || (point.x >= rect.left + r && point.x < rect.right - r) ||
        (point.y >= rect.top + r && point.y < rect.bottom - r)) return true;
    const auto insideCorner = [r](LONG x, LONG y) {
        const long long dx = static_cast<long long>(x);
        const long long dy = static_cast<long long>(y);
        return dx * dx + dy * dy <= static_cast<long long>(r) * r;
    };
    const LONG cx = point.x < rect.left + r ? rect.left + r - 1 : rect.right - r;
    const LONG cy = point.y < rect.top + r ? rect.top + r - 1 : rect.bottom - r;
    return insideCorner(point.x - cx, point.y - cy);
}

COLORREF MixColor(COLORREF first, COLORREF second, int firstWeightPercent) noexcept {
    const int weight = std::clamp(firstWeightPercent, 0, 100);
    const int inverse = 100 - weight;
    return RGB((GetRValue(first) * weight + GetRValue(second) * inverse) / 100,
               (GetGValue(first) * weight + GetGValue(second) * inverse) / 100,
               (GetBValue(first) * weight + GetBValue(second) * inverse) / 100);
}

void SetLayeredStyle(HWND window, BYTE alpha) {
    SetLayeredWindowAttributes(window, kTransparentKey, alpha, LWA_COLORKEY | LWA_ALPHA);
}

std::wstring Utf8ToWide(const std::string& value) {
    if (value.empty()) return {};
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                                           static_cast<int>(value.size()), nullptr, 0);
    if (length <= 0) return {};
    std::wstring result(static_cast<std::size_t>(length), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), result.data(), length) != length) {
        return {};
    }
    return result;
}

HICON LoadSmallIcon(const std::wstring& path) {
    if (path.empty()) return nullptr;

    SHFILEINFO fileInfo{};
    if (SHGetFileInfoW(path.c_str(), 0, &fileInfo, sizeof(fileInfo),
                       SHGFI_ICON | SHGFI_SMALLICON) != 0 && fileInfo.hIcon != nullptr) {
        return fileInfo.hIcon;
    }

    HICON large = nullptr;
    HICON small = nullptr;
    if (ExtractIconExW(path.c_str(), 0, &large, &small, 1) == 0) return nullptr;
    if (small != nullptr) {
        if (large != nullptr) DestroyIcon(large);
        return small;
    }
    return large;
}

std::wstring NormalizeAppIdentityKey(const std::wstring& path) {
    if (path.empty()) return {};
    std::wstring key(MAX_PATH, L'\0');
    DWORD length = GetFullPathNameW(path.c_str(), static_cast<DWORD>(key.size()),
                                    key.data(), nullptr);
    if (length >= key.size() && length <= 32768) {
        key.assign(static_cast<std::size_t>(length), L'\0');
        length = GetFullPathNameW(path.c_str(), static_cast<DWORD>(key.size()),
                                  key.data(), nullptr);
    }
    if (length > 0 && length < key.size()) {
        key.resize(length);
    } else {
        key = path;
    }
    CharLowerBuffW(key.data(), static_cast<DWORD>(key.size()));
    return key;
}

} // namespace

// The system appearance is the only available approximation of what is behind
// the indicator: it floats over the wallpaper and over other applications'
// windows, so the real backdrop is unknowable.
bool SystemUsesDarkAppearance() noexcept {
    if (!g_darkAppearanceCached) {
        g_darkAppearanceValue = QuerySystemDarkAppearanceRegistry();
        g_darkAppearanceCached = true;
    }
    return g_darkAppearanceValue;
}

void InvalidateSystemDarkAppearanceCache() noexcept {
    g_darkAppearanceCached = false;
}

namespace {

// Reads the icon's pixels and hands them to ledge::core::extractIconTint, which
// votes by hue instead of averaging. The reasoning lives in icon_tint.hpp; the
// short version is that averaging a multi-hue icon converges on mud, and mud
// is indistinguishable from the next app's mud on a crowded edge.
std::optional<ledge::core::IconTint> TryGetIconTint(HICON icon) {
    if (!icon) return std::nullopt;
    ICONINFO info{};
    if (!GetIconInfo(icon, &info)) return std::nullopt;

    std::optional<ledge::core::IconTint> tint;
    BITMAP bitmap{};
    if (info.hbmColor != nullptr && GetObjectW(info.hbmColor, sizeof(bitmap), &bitmap) == sizeof(bitmap) &&
        bitmap.bmWidth > 0 && bitmap.bmHeight > 0 && bitmap.bmBitsPixel >= 24) {
        BITMAPINFOHEADER header{};
        header.biSize = sizeof(header);
        header.biWidth = bitmap.bmWidth;
        header.biHeight = -bitmap.bmHeight;
        header.biPlanes = 1;
        header.biBitCount = 32;
        header.biCompression = BI_RGB;
        std::vector<std::uint32_t> pixels(
            static_cast<std::size_t>(bitmap.bmWidth) * static_cast<std::size_t>(bitmap.bmHeight));
        HDC dc = GetDC(nullptr);
        if (dc != nullptr && GetDIBits(dc, info.hbmColor, 0,
                                       static_cast<UINT>(bitmap.bmHeight), pixels.data(),
                                       reinterpret_cast<BITMAPINFO*>(&header), DIB_RGB_COLORS) != 0) {
            // GetDIBits hands back BGRA; core wants tightly packed RGBA with
            // straight alpha. A 24-bit source has no alpha channel at all and
            // comes back as zeroes, which would otherwise reject every pixel.
            const bool sourceHasAlpha = bitmap.bmBitsPixel == 32;
            std::vector<std::uint8_t> rgba;
            rgba.reserve(pixels.size() * 4);
            for (const std::uint32_t pixel : pixels) {
                rgba.push_back(static_cast<std::uint8_t>((pixel >> 16) & 0xffu));
                rgba.push_back(static_cast<std::uint8_t>((pixel >> 8) & 0xffu));
                rgba.push_back(static_cast<std::uint8_t>(pixel & 0xffu));
                rgba.push_back(sourceHasAlpha
                                   ? static_cast<std::uint8_t>((pixel >> 24) & 0xffu)
                                   : static_cast<std::uint8_t>(0xffu));
            }
            tint = ledge::core::extractIconTint(rgba.data(), rgba.size());
            if (!tint.has_value() && sourceHasAlpha) {
                // Some legacy 32-bit icons store a zero alpha channel for every
                // pixel. Treating that as "no icon" would drop a perfectly good
                // icon's colour and fall back to the default blue, so retry once
                // with the alpha channel ignored.
                for (std::size_t i = 3; i < rgba.size(); i += 4) rgba[i] = 0xffu;
                tint = ledge::core::extractIconTint(rgba.data(), rgba.size());
            }
        }
        if (dc != nullptr) ReleaseDC(nullptr, dc);
    }

    if (info.hbmColor != nullptr) DeleteObject(info.hbmColor);
    if (info.hbmMask != nullptr) DeleteObject(info.hbmMask);
    return tint;
}

std::optional<ledge::core::IconTint> CachedIconTintForApp(
    const std::wstring& imagePath, HICON icon) {
    const std::wstring key = NormalizeAppIdentityKey(imagePath);
    if (key.empty()) return TryGetIconTint(icon);

    const auto cached = g_iconTintCache.find(key);
    if (cached != g_iconTintCache.end()) return cached->second;

    const auto tint = TryGetIconTint(icon);
    if (g_iconTintCache.size() >= kMaxIconTintCacheEntries && !g_iconTintCacheOrder.empty()) {
        g_iconTintCache.erase(g_iconTintCacheOrder.front());
        g_iconTintCacheOrder.pop_front();
    }
    if (g_iconTintCache.emplace(key, tint).second) {
        g_iconTintCacheOrder.push_back(key);
    }
    return tint;
}

void DrawRounded(HDC dc, const RECT& bounds, COLORREF fill, COLORREF border, int radius,
                 int borderWidth = 1) {
    const int width = std::max(0L, bounds.right - bounds.left);
    const int height = std::max(0L, bounds.bottom - bounds.top);
    if (width == 0 || height == 0) return;

    HBRUSH brush = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_INSIDEFRAME, std::max(1, borderWidth), border);
    if (brush == nullptr || pen == nullptr) {
        if (brush != nullptr) DeleteObject(brush);
        if (pen != nullptr) DeleteObject(pen);
        return;
    }
    const int safeRadius = std::max(1, std::min({radius, width, height}));
    const HGDIOBJ oldBrush = SelectObject(dc, brush);
    const HGDIOBJ oldPen = SelectObject(dc, pen);
    RoundRect(dc, bounds.left, bounds.top, bounds.right, bounds.bottom,
              safeRadius, safeRadius);
    SelectObject(dc, oldBrush);
    SelectObject(dc, oldPen);
    DeleteObject(brush);
    DeleteObject(pen);
}

void DrawPinGlyph(HDC dc, int centerX, int centerY, UINT dpi, COLORREF color) {
    const LONG headHalfWidth = std::max(1L, ScaleLogical(7, dpi));
    const LONG headTop = ScaleLogical(8, dpi);
    const LONG headBottom = ScaleLogical(2, dpi);
    const LONG corner = std::max(1L, ScaleLogical(3, dpi));
    const LONG neckHalfWidth = std::max(1L, ScaleLogical(2, dpi));
    const LONG neckBottom = ScaleLogical(6, dpi);
    const LONG footY = ScaleLogical(6, dpi);
    const LONG tipY = ScaleLogical(12, dpi);
    const LONG lineWidth = std::max(1L, ScaleLogical(2, dpi));

    HPEN pen = CreatePen(PS_SOLID, static_cast<int>(lineWidth), color);
    HBRUSH brush = CreateSolidBrush(color);
    if (pen == nullptr || brush == nullptr) {
        if (pen != nullptr) DeleteObject(pen);
        if (brush != nullptr) DeleteObject(brush);
        return;
    }

    const HGDIOBJ oldPen = SelectObject(dc, pen);
    const HGDIOBJ oldBrush = SelectObject(dc, brush);
    RoundRect(dc, centerX - headHalfWidth, centerY - headTop,
              centerX + headHalfWidth, centerY + headBottom,
              corner, corner);

    RECT neck{centerX - neckHalfWidth, centerY,
              centerX + neckHalfWidth, centerY + neckBottom};
    FillRect(dc, &neck, brush);

    POINT needle[] = {
        {centerX - neckHalfWidth, centerY + footY - lineWidth},
        {centerX, centerY + tipY},
        {centerX + neckHalfWidth, centerY + footY - lineWidth},
    };
    Polygon(dc, needle, static_cast<int>(sizeof(needle) / sizeof(needle[0])));

    MoveToEx(dc, centerX - headHalfWidth, centerY + footY, nullptr);
    LineTo(dc, centerX + headHalfWidth, centerY + footY);
    SelectObject(dc, oldBrush);
    SelectObject(dc, oldPen);
    DeleteObject(brush);
    DeleteObject(pen);
}
}

EdgeIndicator::~EdgeIndicator() {
    Destroy();
}

bool EdgeIndicator::Create(HINSTANCE instance, HWND owner, RestoreHandler onRestore, HoverHandler onHover,
                           ContextMenuHandler onContextMenu,
                           PointerExitedHandler onPointerExited) {
    if (initialized_) {
        Log(L"Edge indicator Create called more than once; retaining the original owner and handlers");
        return EnsureWindow();
    }
    if (instance == nullptr) {
        Log(L"Cannot create edge indicator without an instance handle");
        return false;
    }

    const DWORD threadId = GetCurrentThreadId();
    DWORD ownerThreadId = 0;
    DWORD ownerProcessId = 0;
    if (owner != nullptr) {
        ownerThreadId = GetWindowThreadProcessId(owner, &ownerProcessId);
        if (ownerThreadId == 0 || ownerProcessId != GetCurrentProcessId() || ownerThreadId != threadId) {
            Log(L"Cannot create edge indicator with an invalid owner %p", owner);
            return false;
        }
    }

    instance_ = instance;
    owner_ = owner;
    threadId_ = threadId;
    ownerThreadId_ = ownerThreadId;
    ownerProcessId_ = ownerProcessId;
    onRestore_ = std::move(onRestore);
    onHover_ = std::move(onHover);
    onPointerExited_ = std::move(onPointerExited);
    onContextMenu_ = std::move(onContextMenu);
    initialized_ = true;
    if (EnsureWindow()) return true;

    initialized_ = false;
    onRestore_ = {};
    onHover_ = {};
    onPointerExited_ = {};
    onContextMenu_ = {};
    return false;
}

bool EdgeIndicator::HasLiveWindow() const noexcept {
    return !windowDestroying_ && window_ != nullptr && IsWindow(window_) != FALSE &&
           GetWindowLongPtrW(window_, GWLP_USERDATA) == reinterpret_cast<LONG_PTR>(this) &&
           reinterpret_cast<const void*>(GetPropW(window_, kInstanceProperty)) ==
               static_cast<const void*>(this);
}

bool EdgeIndicator::EnsureWindow() {
    if (!initialized_) return false;
    if (threadId_ == 0 || GetCurrentThreadId() != threadId_) {
        Log(L"Edge indicator window access attempted from a non-owning thread");
        return false;
    }
    if (windowDestroying_) {
        Log(L"Edge indicator recreation deferred while its HWND is being destroyed");
        return false;
    }
    if (window_ != nullptr) {
        if (HasLiveWindow()) return true;
        const HWND staleWindow = window_;
        if (IsWindow(staleWindow)) {
            const HANDLE instanceMarker = GetPropW(staleWindow, kInstanceProperty);
            if (instanceMarker == reinterpret_cast<HANDLE>(this)) {
                // The HWND is still our window, but its dispatch pointer is
                // corrupt or stale. Disconnect it before destruction so an
                // old userdata value cannot receive another callback.
                Log(L"Destroying stale edge indicator HWND %p with mismatched userdata",
                    staleWindow);
                SetWindowLongPtrW(staleWindow, GWLP_USERDATA, 0);
                RemovePropW(staleWindow, kInstanceProperty);
                if (!DestroyWindow(staleWindow) && IsWindow(staleWindow)) {
                    Log(L"Could not destroy stale edge indicator HWND %p: %lu; retry deferred",
                        staleWindow, GetLastError());
                    return false;
                }
            } else {
                // This may be a recycled HWND or another indicator instance.
                // Do not destroy a window whose ownership we cannot prove and
                // do not build a second indicator in the same recovery turn.
                Log(L"Abandoning live stale edge indicator HWND %p (userdata=%p marker=%p); "
                    L"recreation deferred",
                    staleWindow,
                    reinterpret_cast<void*>(GetWindowLongPtrW(staleWindow, GWLP_USERDATA)),
                    instanceMarker);
                window_ = nullptr;
                return false;
            }
        }
        Log(L"Discarding stale edge indicator HWND %p before recreation", staleWindow);
        window_ = nullptr;
    }
    if (instance_ == nullptr) {
        Log(L"Cannot recreate edge indicator without an instance handle");
        return false;
    }
    if (owner_ != nullptr) {
        DWORD ownerProcessId = 0;
        const DWORD ownerThreadId = GetWindowThreadProcessId(owner_, &ownerProcessId);
        if (ownerThreadId == 0 || ownerThreadId != ownerThreadId_ ||
            ownerProcessId != ownerProcessId_ || ownerProcessId != GetCurrentProcessId()) {
            Log(L"Cannot recreate edge indicator because owner %p is no longer valid", owner_);
            return false;
        }
    }

    WNDCLASSEXW klass{sizeof(WNDCLASSEXW)};
    klass.hInstance = instance_;
    klass.lpfnWndProc = &EdgeIndicator::WindowProc;
    klass.lpszClassName = kClassName;
    klass.hCursor = LoadCursorW(nullptr, IDC_HAND);
    klass.hbrBackground = nullptr;
    if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        Log(L"RegisterClassExW(edge indicator) failed: %lu", GetLastError());
        return false;
    }

    const HWND created = CreateWindowExW(
        WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED,
        kClassName,
        L"Ledge",
        WS_POPUP,
        0,
        0,
        kDefaultIconSize,
        120,
        owner_,
        nullptr,
        instance_,
        this);
    if (!created) {
        Log(L"CreateWindowExW(edge indicator) failed: %lu", GetLastError());
        return false;
    }
    window_ = created;
    SetLayeredStyle(window_, opacity_);
    return true;
}

void EdgeIndicator::SetWindowDestroyedHandler(DestroyedHandler handler) {
    onDestroyed_ = std::move(handler);
}

bool EdgeIndicator::Show(const RECT& targetRect, const RECT& workArea, bool rightEdge, UINT dpi) {
    targetRect_ = targetRect;
    workArea_ = workArea;
    rightEdge_ = rightEdge;
    dpi_ = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    if (!EnsureWindow()) return false;
    return ApplyLayout(true);
}

void EdgeIndicator::RefreshIconAccentColor() {
    hasIconAccentColor_ = iconTint_.has_value();
    if (!hasIconAccentColor_) return;
    InvalidateSystemDarkAppearanceCache();
    darkAppearance_ = SystemUsesDarkAppearance();
    hasAppearance_ = true;
    const ledge::core::Rgb8 resolved =
        ledge::core::resolveIconTint(*iconTint_, darkAppearance_);
    iconAccentColor_ = RGB(resolved.red, resolved.green, resolved.blue);
}

COLORREF EdgeIndicator::AppAccentColor(const std::wstring& imagePath) {
    constexpr COLORREF kDefaultAccent = RGB(10, 132, 255);
    HICON icon = LoadSmallIcon(imagePath);
    if (icon == nullptr) return kDefaultAccent;

    const auto tint = CachedIconTintForApp(imagePath, icon);
    DestroyIcon(icon);
    if (!tint.has_value()) return kDefaultAccent;

    const ledge::core::Rgb8 resolved =
        ledge::core::resolveIconTint(*tint, SystemUsesDarkAppearance());
    return RGB(resolved.red, resolved.green, resolved.blue);
}

void EdgeIndicator::SetAppIdentity(const std::string& imagePath) {
    if (appIcon_ != nullptr) {
        DestroyIcon(appIcon_);
        appIcon_ = nullptr;
    }
    iconTint_.reset();
    const std::wstring path = Utf8ToWide(imagePath);
    appImagePath_ = path;
    appIcon_ = LoadSmallIcon(path);
    if (appIcon_ != nullptr) {
        iconTint_ = CachedIconTintForApp(path, appIcon_);
    }
    ApplyAppearance(appearanceConfig_);
    if (HasLiveWindow()) InvalidateRect(window_, nullptr, FALSE);
}

void EdgeIndicator::ApplyAppearance(const AppConfig& config) {
    appearanceConfig_ = config;
    const auto customColor = config.ConfiguredIndicatorColor(appImagePath_);
    usesCustomColor_ = customColor.has_value();
    showTab_ = config.indicatorShowTab;
    const LONG nextIconSize = std::clamp<LONG>(
        static_cast<LONG>(std::lround(config.indicatorIconSize)), 24L, 64L);
    const bool layoutChanged = iconSizeLogical_ != nextIconSize;
    iconSizeLogical_ = nextIconSize;
    railWidthLogical_ = std::max(1L, static_cast<LONG>(std::lround(config.indicatorRailWidth)));
    // Re-resolve rather than reuse the stored colour: the seed keeps hue and
    // saturation only, and how light it has to be depends on the appearance in
    // force right now. Tick() also follows later theme changes without making
    // the indicator re-enter its layout path.
    RefreshIconAccentColor();
    accentColor_ = customColor.value_or(hasIconAccentColor_ ? iconAccentColor_ : RGB(10, 132, 255));
    const double bounded = std::clamp(config.indicatorOpacity, 0.2, 1.0);
    opacity_ = static_cast<BYTE>(std::lround(bounded * 255.0));
    // Reflow immediately when the icon size changes; otherwise the running
    // indicator would keep its old HWND width until the next window event.
    if (layoutChanged && HasLiveWindow() && IsWindowVisible(window_)) {
        ApplyLayout(false);
    } else if (HasLiveWindow()) {
        RefreshHoverState();
    }
    SetVisualTarget(hovered_ || pinned_);
    if (HasLiveWindow()) {
        const BYTE effective = static_cast<BYTE>(std::lround(
            static_cast<double>(opacity_) +
            (255.0 - static_cast<double>(opacity_)) * visualProgress_));
        SetLayeredStyle(window_, effective);
        InvalidateRect(window_, nullptr, FALSE);
    }
}

void EdgeIndicator::SetVisualTarget(bool active) {
    const double nextTarget = active ? 1.0 : 0.0;
    if (visualTarget_ == nextTarget && visualClockStarted_) return;
    if (!visualClockStarted_ && visualProgress_ == nextTarget) {
        visualTarget_ = nextTarget;
        return;
    }
    visualStart_ = visualProgress_;
    visualTarget_ = nextTarget;
    visualStartedAt_ = NowSeconds();
    visualClockStarted_ = visualStart_ != visualTarget_;
}

double EdgeIndicator::NowSeconds() noexcept {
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

void EdgeIndicator::Tick() {
    if (!HasLiveWindow()) return;

    // Match macOS viewDidChangeEffectiveAppearance: the stored icon seed is
    // stable, and SystemUsesDarkAppearance() reads the shared dark-mode cache.
    if (!usesCustomColor_ && iconTint_.has_value()) {
        const bool dark = SystemUsesDarkAppearance();
        if (!hasAppearance_ || dark != darkAppearance_) {
            darkAppearance_ = dark;
            hasAppearance_ = true;
            const ledge::core::Rgb8 resolved =
                ledge::core::resolveIconTint(*iconTint_, darkAppearance_);
            iconAccentColor_ = RGB(resolved.red, resolved.green, resolved.blue);
            if (!usesCustomColor_) {
                accentColor_ = iconAccentColor_;
                InvalidateRect(window_, nullptr, FALSE);
            }
        }
    }

    if (!visualClockStarted_) return;
    const double normalized = std::clamp(
        (NowSeconds() - visualStartedAt_) / kAppearanceDurationSeconds, 0.0, 1.0);
    const double eased = ledge::core::animationProgress(
        ledge::core::AnimationStyle::systemDefault, normalized);
    visualProgress_ = visualStart_ + (visualTarget_ - visualStart_) * eased;
    if (normalized >= 1.0) {
        visualProgress_ = visualTarget_;
        visualClockStarted_ = false;
    }
    const BYTE effective = static_cast<BYTE>(std::lround(
        static_cast<double>(opacity_) +
        (255.0 - static_cast<double>(opacity_)) * visualProgress_));
    SetLayeredStyle(window_, effective);
    InvalidateRect(window_, nullptr, FALSE);
}

void EdgeIndicator::SetStackLayout(int index, int count) {
    const int nextCount = std::max(1, count);
    const int nextIndex = std::clamp(index, 0, nextCount - 1);
    if (stackIndex_ == nextIndex && stackCount_ == nextCount) return;
    stackIndex_ = nextIndex;
    stackCount_ = nextCount;
    if (HasLiveWindow() && IsWindowVisible(window_)) ApplyLayout(false);
}

void EdgeIndicator::SetStackIndex(int index) {
    SetStackLayout(index, stackCount_);
}

void EdgeIndicator::SetSegment(LONG top, LONG height) {
    const LONG boundedHeight = std::max(1L, height);
    if (hasSegment_ && segmentTop_ == top && segmentHeight_ == boundedHeight) return;
    hasSegment_ = true;
    segmentTop_ = top;
    segmentHeight_ = boundedHeight;
    if (HasLiveWindow() && IsWindowVisible(window_)) ApplyLayout(false);
}

void EdgeIndicator::ClearSegment() {
    if (!hasSegment_) return;
    hasSegment_ = false;
    if (HasLiveWindow() && IsWindowVisible(window_)) ApplyLayout(false);
}

void EdgeIndicator::SetOrdinal(int ordinal) {
    const int next = std::max(0, ordinal);
    if (ordinal_ == next) return;
    ordinal_ = next;
    if (HasLiveWindow()) InvalidateRect(window_, nullptr, TRUE);
}

bool EdgeIndicator::ApplyLayout(bool show) {
    if (!HasLiveWindow()) return false;

    if (workArea_.right <= workArea_.left || workArea_.bottom <= workArea_.top) {
        Log(L"Cannot lay out edge indicator in an empty work area");
        return false;
    }

    const LONG workWidth = workArea_.right - workArea_.left;
    const LONG workHeight = workArea_.bottom - workArea_.top;
    const LONG width = std::min<LONG>(ScaleLogical(iconSizeLogical_, dpi_), workWidth);
    if (width <= 0 || workHeight <= 0) return false;

    // Preserve the existing target/segment height so multi-window stack and
    // lifetime behavior stay unchanged. Only the centered rounded icon below
    // is visible and interactive inside this transparent host.
    const LONG targetHeight = std::max<LONG>(1L, targetRect_.bottom - targetRect_.top);
    const LONG naturalHeight = hasSegment_
        // Core already degrades segments below the preferred minimum when the
        // work area cannot fit every entry. Do not turn those valid short
        // segments back into full-height overlays here, or same-edge entries
        // overlap again on small/high-DPI work areas.
        ? std::clamp(segmentHeight_, 1L, workHeight)
        : std::min(targetHeight, workHeight);
    LONG height = std::min(naturalHeight, workHeight);
    LONG top = workArea_.top;
    if (hasSegment_) {
        top = segmentTop_;
        top = ClampCoordinate(top, workArea_.top, workArea_.bottom - height);
    } else if (stackCount_ == 1) {
        // Preserve the natural location for a single indicator.
        top = ClampCoordinate(targetRect_.top, workArea_.top, workArea_.bottom - height);
    } else {
        // Divide the work area into stable lanes. This keeps indicators
        // clickable when several windows share one edge instead of clamping
        // them all to the bottom of the monitor.
        const LONG laneHeight = std::max(1L, workHeight / stackCount_);
        height = std::min(naturalHeight, laneHeight);
        const LONG laneTop = workArea_.top + laneHeight * stackIndex_;
        top = laneTop + std::max(0L, (laneHeight - height) / 2);
        if (top + height > workArea_.bottom) top = workArea_.bottom - height;
        top = std::max(workArea_.top, top);
    }
    const LONG left = rightEdge_
        ? ClampCoordinate(workArea_.right - width, workArea_.left, workArea_.right - width)
        : workArea_.left;
    if (!SetWindowPos(window_, HWND_TOPMOST, left, top, width, height,
                      SWP_NOACTIVATE | (show ? SWP_SHOWWINDOW : 0))) {
        Log(L"SetWindowPos(edge indicator) failed: %lu", GetLastError());
        return false;
    }
    const BYTE effective = static_cast<BYTE>(std::lround(
        static_cast<double>(opacity_) +
        (255.0 - static_cast<double>(opacity_)) * visualProgress_));
    SetLayeredStyle(window_, effective);
    RefreshHoverState();
    InvalidateRect(window_, nullptr, FALSE);
    return true;
}

void EdgeIndicator::SetPinned(bool pinned) {
    if (pinned_ == pinned) return;
    pinned_ = pinned;
    SetVisualTarget(hovered_ || pinned_);
    if (HasLiveWindow()) {
        InvalidateRect(window_, nullptr, FALSE);
    }
}

void EdgeIndicator::RefreshHoverState() {
    if (!HasLiveWindow()) return;
    if (!IsWindowVisible(window_)) {
        const bool wasHovered = hovered_ || trackingMouse_;
        if (wasHovered) {
            trackingMouse_ = false;
            hovered_ = false;
            SetVisualTarget(pinned_);
            if (onHover_) onHover_(false);
        }
        return;
    }

    POINT cursor{};
    const bool inside = GetCursorPos(&cursor) && HitTestVisibleRegion(cursor);
    if (inside) {
        const bool wasHovered = hovered_;
        hovered_ = true;
        SetVisualTarget(true);
        if (!trackingMouse_) {
            TRACKMOUSEEVENT tracking{sizeof(tracking), TME_LEAVE, window_, 0};
            // A refused registration leaves the flag false so the next move retries;
            // recording it as tracked would wait forever for a WM_MOUSELEAVE.
            trackingMouse_ = TrackMouseEvent(&tracking) != FALSE;
        }
        // ApplyLayout() can itself be called from the hover callback while the
        // cursor remains inside the indicator. Notify only on the actual edge
        // transition; otherwise ReflowIndicators() recurses until stack overflow.
        if (!wasHovered && onHover_) onHover_(true);
    } else if (hovered_ || trackingMouse_) {
        const bool wasHovered = hovered_ || trackingMouse_;
        hovered_ = false;
        SetVisualTarget(pinned_);
        trackingMouse_ = false;
        if (wasHovered && onHover_) onHover_(false);
    }
}

void EdgeIndicator::Hide() {
    if (HasLiveWindow()) {
        if (GetCapture() == window_) ReleaseCapture();
        pressed_ = false;
        const bool wasHovered = hovered_ || trackingMouse_;
        trackingMouse_ = false;
        hovered_ = false;
        visualProgress_ = 0.0;
        visualStart_ = 0.0;
        visualTarget_ = 0.0;
        visualClockStarted_ = false;
        ShowWindow(window_, SW_HIDE);
        if (wasHovered && onHover_) onHover_(false);
        if (wasHovered && onPointerExited_) onPointerExited_();
    }
}

void EdgeIndicator::Destroy() {
    visualClockStarted_ = false;
    initialized_ = false;
    onRestore_ = {};
    onHover_ = {};
    onPointerExited_ = {};
    onContextMenu_ = {};
    if (HasLiveWindow()) {
        if (GetCapture() == window_) ReleaseCapture();
        pressed_ = false;
        trackingMouse_ = false;
        hovered_ = false;
        DestroyWindow(window_);
    }
    window_ = nullptr;
    windowDestroying_ = false;
    owner_ = nullptr;
    instance_ = nullptr;
    threadId_ = 0;
    ownerThreadId_ = 0;
    ownerProcessId_ = 0;
    if (appIcon_ != nullptr) {
        DestroyIcon(appIcon_);
        appIcon_ = nullptr;
    }
}

bool EdgeIndicator::HitTestVisibleRegion(POINT screenPoint) const {
    if (!HasLiveWindow()) return false;

    POINT clientPoint = screenPoint;
    if (!ScreenToClient(window_, &clientPoint)) return false;
    RECT bounds{};
    if (!GetClientRect(window_, &bounds)) return false;

    const LONG width = bounds.right - bounds.left;
    const LONG height = bounds.bottom - bounds.top;
    if (width <= 0 || height <= 0) return false;

    RECT rail = EdgeRailRect(bounds, rightEdge_, railWidthLogical_, dpi_);
    if (PtInRect(&rail, clientPoint)) return true;
    if (!showTab_) return false;
    const LONG iconSize = std::min<LONG>(
        {width, height, ScaleLogical(iconSizeLogical_, dpi_)});
    RECT icon{bounds.left, bounds.top, bounds.right, bounds.top + iconSize};
    icon.top = bounds.top + std::max<LONG>(0L, (height - iconSize) / 2);
    icon.bottom = icon.top + iconSize;
    const LONG radius = std::min<LONG>(iconSize / 4, ScaleLogical(10, dpi_));
    return PointInRoundedRect(icon, clientPoint, radius);
}

bool EdgeIndicator::IsPointInVisibleRegion(POINT screenPoint) const {
    return HitTestVisibleRegion(screenPoint);
}

LRESULT CALLBACK EdgeIndicator::WindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    auto* self = reinterpret_cast<EdgeIndicator*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto* create = reinterpret_cast<CREATESTRUCTW*>(lParam);
        self = static_cast<EdgeIndicator*>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        if (self != nullptr) {
            SetPropW(window, kInstanceProperty, reinterpret_cast<HANDLE>(self));
        }
    }
    return self ? self->HandleMessage(window, message, wParam, lParam)
                : DefWindowProcW(window, message, wParam, lParam);
}

LRESULT EdgeIndicator::HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    switch (message) {
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_DPICHANGED: {
            const UINT nextDpi = HIWORD(wParam);
            if (nextDpi != 0 && nextDpi != dpi_) {
                dpi_ = nextDpi;
                ApplyLayout(false);
            }
            return 0;
        }
        case WM_SETTINGCHANGE: {
            const auto* section = reinterpret_cast<const wchar_t*>(lParam);
            if (section == nullptr || _wcsicmp(section, L"ImmersiveColorSet") == 0) {
                InvalidateSystemDarkAppearanceCache();
                if (!usesCustomColor_ && iconTint_.has_value()) {
                    RefreshIconAccentColor();
                    accentColor_ = iconAccentColor_;
                    if (HasLiveWindow()) InvalidateRect(window_, nullptr, FALSE);
                }
            }
            return 0;
        }
        case WM_NCHITTEST: {
            POINT point{GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
            return HitTestVisibleRegion(point) ? HTCLIENT : HTTRANSPARENT;
        }
        case WM_MOUSEMOVE:
            // The popup keeps the target-height host for safe reflow, but only
            // the rounded icon surface is a real hover/click target.
            RefreshHoverState();
            return 0;
        case WM_MOUSELEAVE:
            trackingMouse_ = false;
            hovered_ = false;
            SetVisualTarget(pinned_);
            InvalidateRect(window_, nullptr, FALSE);
            if (onHover_) onHover_(false);
            if (onPointerExited_) onPointerExited_();
            return 0;
        case WM_LBUTTONDOWN: {
            POINT point{};
            if (!GetCursorPos(&point) || !HitTestVisibleRegion(point)) {
                return HTTRANSPARENT;
            }
            pressed_ = true;
            SetCapture(window);
            // Commit on mouseDown, matching macOS, and ignore transparent host
            // pixels so the removed rail cannot swallow desktop input.
            if (onRestore_) onRestore_();
            return 0;
        }
        case WM_LBUTTONUP:
            if (pressed_ && GetCapture() == window) ReleaseCapture();
            pressed_ = false;
            return 0;
        case WM_RBUTTONDOWN: {
            POINT point{};
            if (!GetCursorPos(&point) || !HitTestVisibleRegion(point)) {
                return HTTRANSPARENT;
            }
            if (onContextMenu_) onContextMenu_(point);
            return 0;
        }
        case WM_RBUTTONUP:
            return 0;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            HDC dc = BeginPaint(window, &paint);
            RECT bounds{};
            GetClientRect(window, &bounds);

            // Only the rail and optional icon are visible; the remaining host
            // stays transparent and does not intercept input.
            HBRUSH transparent = CreateSolidBrush(kTransparentKey);
            FillRect(dc, &bounds, transparent);
            DeleteObject(transparent);

            RECT rail = EdgeRailRect(bounds, rightEdge_, railWidthLogical_, dpi_);
            const COLORREF railColor = MixColor(
                accentColor_, GetSysColor(COLOR_WINDOW), hovered_ || pinned_ ? 88 : 50);
            HBRUSH railBrush = CreateSolidBrush(railColor);
            FillRect(dc, &rail, railBrush);
            DeleteObject(railBrush);

            if (showTab_) {
                const double visual = std::clamp(visualProgress_, 0.0, 1.0);
                const LONG iconExtent = std::min<LONG>(
                    {bounds.right - bounds.left, bounds.bottom - bounds.top,
                     ScaleLogical(iconSizeLogical_, dpi_)});
                RECT icon{bounds.left, bounds.top, bounds.right, bounds.top + iconExtent};
                icon.top = bounds.top + std::max<LONG>(
                    0L, ((bounds.bottom - bounds.top) - iconExtent) / 2);
                icon.bottom = icon.top + iconExtent;

                RECT shadow = icon;
                OffsetRect(&shadow, 0, ScaleLogical(2, dpi_));
                const COLORREF systemWindow = GetSysColor(COLOR_WINDOW);
                const COLORREF systemText = GetSysColor(COLOR_WINDOWTEXT);
                const LONG radius = std::min<LONG>(iconExtent / 4, ScaleLogical(10, dpi_));
                DrawRounded(dc, shadow, MixColor(systemWindow, RGB(0, 0, 0), 78),
                            MixColor(systemWindow, RGB(0, 0, 0), 78), radius);
                const COLORREF fill = MixColor(
                    accentColor_, systemWindow,
                    static_cast<int>(std::lround(18.0 + 30.0 * visual)));
                // Brand hairline ring (2026-10-12 UI refresh, direction B; same pair of
                // colours as the app icon and macOS EdgeIndicatorView.ring): charcoal on
                // light surfaces, the icon's ivory bar on dark ones. It strengthens with
                // hover/pin so the rest state stays quiet and the active state reads as
                // "that worked". Not a rail or handle: no extra width, no extra hit area.
                const int surfaceLuma = GetRValue(systemWindow) * 299 +
                    GetGValue(systemWindow) * 587 + GetBValue(systemWindow) * 114;
                const COLORREF brandInk = surfaceLuma < 128000
                    ? RGB(0xE8, 0xE6, 0xE1) : RGB(0x2B, 0x2C, 0x2F);
                const COLORREF border = MixColor(
                    brandInk, MixColor(accentColor_, systemText, 40),
                    static_cast<int>(std::lround(40.0 + 45.0 * visual)));
                const int borderWidth = visual > 0.5
                    ? static_cast<int>(std::max(1L, ScaleLogical(2, dpi_))) : 1;
                DrawRounded(dc, icon, fill, border, radius, borderWidth);

                const LONG inset = ScaleLogical(5, dpi_);
                const LONG glyphExtent = std::clamp<LONG>(
                    iconExtent - inset * 2,
                    ScaleLogical(16, dpi_),
                    ScaleLogical(24, dpi_));
                const LONG badgeHeight = ScaleLogical(11, dpi_);
                const int glyphX = (icon.left + icon.right) / 2;
                const int glyphY = (icon.top + icon.bottom) / 2 +
                                   (ordinal_ > 0 ? static_cast<int>(badgeHeight / 2) : 0);
                if (appIcon_ != nullptr) {
                    DrawIconEx(dc, glyphX - glyphExtent / 2, glyphY - glyphExtent / 2,
                               appIcon_, glyphExtent, glyphExtent, 0, nullptr, DI_NORMAL);
                }

                if (ordinal_ > 0) {
                    const std::wstring label = std::to_wstring(ordinal_);
                    HFONT font = CreateFontW(-MulDiv(11, static_cast<int>(dpi_), USER_DEFAULT_SCREEN_DPI),
                                             0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE,
                                             DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                             CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
                                             L"Segoe UI Variable Text");
                    const HGDIOBJ oldFont = SelectObject(dc, font);
                    SetTextColor(dc, RGB(255, 255, 255));
                    SetBkMode(dc, TRANSPARENT);
                    RECT badge = icon;
                    badge.top += ScaleLogical(1, dpi_);
                    badge.bottom = badge.top + badgeHeight;
                    DrawTextW(dc, label.c_str(), -1, &badge,
                              DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
                    SelectObject(dc, oldFont);
                    DeleteObject(font);
                }
                if (pinned_) {
                    const int pinInset = static_cast<int>(ScaleLogical(8, dpi_));
                    const int pinX = rightEdge_ ? icon.left + pinInset : icon.right - pinInset;
                    const int pinY = icon.top + static_cast<int>(ScaleLogical(11, dpi_));
                    DrawPinGlyph(dc, pinX, pinY, dpi_, RGB(255, 255, 255));
                }
            }
            EndPaint(window, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_DESTROY:
            if (window_ == window) {
                windowDestroying_ = true;
                visualClockStarted_ = false;
            }
            return DefWindowProcW(window, message, wParam, lParam);
        case WM_NCDESTROY: {
            bool notifyHoverEnded = false;
            bool notifyDestroyed = false;
            if (window_ == window) {
                notifyHoverEnded = hovered_ || trackingMouse_;
                notifyDestroyed = true;
                if (GetCapture() == window) ReleaseCapture();
                window_ = nullptr;
                trackingMouse_ = false;
                hovered_ = false;
                pressed_ = false;
                visualClockStarted_ = false;
                windowDestroying_ = false;
            }
            const HoverHandler onHoverEnded =
                notifyHoverEnded && initialized_ ? onHover_ : HoverHandler{};
            const DestroyedHandler onDestroyed =
                notifyDestroyed && initialized_ ? onDestroyed_ : DestroyedHandler{};
            if (notifyDestroyed && initialized_) {
                Log(L"Edge indicator HWND %p was destroyed; recovery notification scheduled", window);
            }
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            RemovePropW(window, kInstanceProperty);
            {
                const LRESULT result = DefWindowProcW(window, message, wParam, lParam);
                if (onHoverEnded) onHoverEnded(false);
                if (notifyHoverEnded && initialized_ && onPointerExited_) {
                    onPointerExited_();
                }
                if (onDestroyed) onDestroyed();
                return result;
            }
        }
        default:
            return DefWindowProcW(window, message, wParam, lParam);
    }
}

}

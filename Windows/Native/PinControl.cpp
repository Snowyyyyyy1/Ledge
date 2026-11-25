#include "PinControl.h"

#include "EdgeIndicator.h"
#include "Log.h"
#include "PinGeometry.h"

#include "ledge/core.hpp"

#include <commctrl.h>

#include <algorithm>
#include <cmath>
#include <iterator>
#include <utility>

namespace ledge::native {
namespace {
constexpr wchar_t kClassName[] = L"LedgeNativePinControl";
constexpr wchar_t kOutlineClassName[] = L"LedgeNativePinOutline";
constexpr COLORREF kTransparentKey = RGB(255, 0, 255);
constexpr double kEnterDurationSeconds = 0.20;
constexpr double kExitDurationSeconds = 0.14;
// macOS PinTabView motion for extending and retracting the tab.
constexpr double kTabMotionSeconds = 0.18;
// The peek strip is the accent at 80% opacity, as on macOS.
constexpr BYTE kPeekAlpha = 204;
// Distance from the window edge and line width of the pinned-window ring.
constexpr LONG kOutlineLogicalWidth = 3;
// Windows 11 window corners are 8 px; the ring sits 3 px outside them.
constexpr LONG kOutlineLogicalRadius = 11;

LONG ScaleLogical(LONG value, UINT dpi) noexcept {
    const UINT effectiveDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    return MulDiv(value, static_cast<int>(effectiveDpi), USER_DEFAULT_SCREEN_DPI);
}

COLORREF MixColor(COLORREF first, COLORREF second, int firstWeightPercent) noexcept {
    const int weight = std::clamp(firstWeightPercent, 0, 100);
    const int inverse = 100 - weight;
    return RGB((GetRValue(first) * weight + GetRValue(second) * inverse) / 100,
               (GetGValue(first) * weight + GetGValue(second) * inverse) / 100,
               (GetBValue(first) * weight + GetBValue(second) * inverse) / 100);
}

bool SetLayeredStyle(HWND window, BYTE alpha) noexcept {
    return SetLayeredWindowAttributes(window, kTransparentKey, alpha,
                                      LWA_COLORKEY | LWA_ALPHA) != FALSE;
}

bool HasVisibleStyle(HWND window) noexcept {
    return window != nullptr &&
           (GetWindowLongPtrW(window, GWL_STYLE) & WS_VISIBLE) != 0;
}

void HideIfVisible(HWND window) noexcept {
    if (HasVisibleStyle(window)) ShowWindow(window, SW_HIDE);
}

void DrawRounded(HDC dc, const RECT& bounds, COLORREF fill, COLORREF border, int radius) {
    const int width = std::max(0L, bounds.right - bounds.left);
    const int height = std::max(0L, bounds.bottom - bounds.top);
    if (width == 0 || height == 0) return;

    HBRUSH brush = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, 1, border);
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
    Polygon(dc, needle, static_cast<int>(std::size(needle)));

    MoveToEx(dc, centerX - headHalfWidth, centerY + footY, nullptr);
    LineTo(dc, centerX + headHalfWidth, centerY + footY);
    SelectObject(dc, oldBrush);
    SelectObject(dc, oldPen);
    DeleteObject(brush);
    DeleteObject(pen);
}

// Relative luminance, the same rule macOS uses to pick the pin colour on a
// pinned tab: a pale accent needs a dark pin.
bool IsLightColor(COLORREF color) noexcept {
    const double luminance = 0.2126 * GetRValue(color) + 0.7152 * GetGValue(color) +
                             0.0722 * GetBValue(color);
    return luminance > 0.6 * 255.0;
}

COLORREF Gray(double level) noexcept {
    const auto value = static_cast<BYTE>(std::lround(std::clamp(level, 0.0, 1.0) * 255.0));
    return RGB(value, value, value);
}

PinRect ToPinRect(const RECT& rect) noexcept {
    return {rect.left, rect.top, rect.right, rect.bottom};
}

RECT ToRect(const PinRect& rect) noexcept {
    return {rect.left, rect.top, rect.right, rect.bottom};
}
}

PinControl::~PinControl() {
    Destroy();
}

bool PinControl::Create(HINSTANCE instance, HWND owner, ToggleHandler onToggle) {
    if (initialized_) {
        Log(L"Pin control Create called more than once; retaining the original owner and handler");
        return EnsureWindow();
    }
    if (instance == nullptr) {
        Log(L"Cannot create pin control without an instance handle");
        return false;
    }

    const DWORD threadId = GetCurrentThreadId();
    DWORD ownerThreadId = 0;
    DWORD ownerProcessId = 0;
    if (owner != nullptr) {
        ownerThreadId = GetWindowThreadProcessId(owner, &ownerProcessId);
        if (ownerThreadId == 0 || ownerProcessId != GetCurrentProcessId() || ownerThreadId != threadId) {
            Log(L"Cannot create pin control with an invalid owner %p", owner);
            return false;
        }
    }

    instance_ = instance;
    owner_ = owner;
    threadId_ = threadId;
    ownerThreadId_ = ownerThreadId;
    ownerProcessId_ = ownerProcessId;
    onToggle_ = std::move(onToggle);
    tooltipText_ = L"固定展开";
    initialized_ = true;
    if (EnsureWindow()) return true;

    initialized_ = false;
    onToggle_ = {};
    return false;
}

bool PinControl::HasLiveWindow() const noexcept {
    return !windowDestroying_ && window_ != nullptr && IsWindow(window_) != FALSE &&
           GetWindowLongPtrW(window_, GWLP_USERDATA) == reinterpret_cast<LONG_PTR>(this);
}

bool PinControl::EnsureTooltip() {
    if (threadId_ == 0 || GetCurrentThreadId() != threadId_) {
        Log(L"Pin control tooltip access attempted from a non-owning thread");
        return false;
    }
    if (!HasLiveWindow()) return false;
    if (tooltip_ != nullptr) {
        if (IsWindow(tooltip_) != FALSE && GetWindow(tooltip_, GW_OWNER) == window_) return true;
        Log(L"Discarding stale pin control tooltip HWND %p", tooltip_);
        tooltip_ = nullptr;
    }

    tooltip_ = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_NOACTIVATE, TOOLTIPS_CLASSW, nullptr,
        WS_POPUP | TTS_ALWAYSTIP | TTS_NOPREFIX,
        CW_USEDEFAULT, CW_USEDEFAULT, CW_USEDEFAULT, CW_USEDEFAULT,
        window_, nullptr, instance_, nullptr);
    if (!tooltip_) {
        Log(L"CreateWindowExW(pin control tooltip) failed: %lu", GetLastError());
        return false;
    }

    TOOLINFOW tool{sizeof(tool)};
    tool.uFlags = TTF_IDISHWND | TTF_SUBCLASS;
    tool.hwnd = window_;
    tool.uId = reinterpret_cast<UINT_PTR>(window_);
    tool.lpszText = tooltipText_.data();
    SendMessageW(tooltip_, TTM_ADDTOOLW, 0, reinterpret_cast<LPARAM>(&tool));
    SendMessageW(tooltip_, TTM_SETMAXTIPWIDTH, 0, 260);
    return true;
}

bool PinControl::EnsureWindow() {
    if (!initialized_) return false;
    if (threadId_ == 0 || GetCurrentThreadId() != threadId_) {
        Log(L"Pin control window access attempted from a non-owning thread");
        return false;
    }
    if (windowDestroying_) {
        Log(L"Pin control recreation deferred while its HWND is being destroyed");
        return false;
    }
    if (window_ != nullptr) {
        if (HasLiveWindow()) {
            EnsureTooltip();
            return true;
        }
        Log(L"Discarding stale pin control HWND %p before recreation", window_);
        ClearPointerState(nullptr, false);
        window_ = nullptr;
        tooltip_ = nullptr;
        presented_ = false;
        hasAppliedFrame_ = false;
        hasAppliedAlpha_ = false;
    }
    if (instance_ == nullptr) {
        Log(L"Cannot recreate pin control without an instance handle");
        return false;
    }
    if (owner_ != nullptr) {
        DWORD ownerProcessId = 0;
        const DWORD ownerThreadId = GetWindowThreadProcessId(owner_, &ownerProcessId);
        if (ownerThreadId == 0 || ownerThreadId != ownerThreadId_ ||
            ownerProcessId != ownerProcessId_ || ownerProcessId != GetCurrentProcessId()) {
            Log(L"Cannot recreate pin control because owner %p is no longer valid", owner_);
            return false;
        }
    }

    INITCOMMONCONTROLSEX controls{sizeof(controls), ICC_WIN95_CLASSES};
    InitCommonControlsEx(&controls);

    WNDCLASSEXW klass{sizeof(WNDCLASSEXW)};
    klass.hInstance = instance_;
    klass.lpfnWndProc = &PinControl::WindowProc;
    klass.lpszClassName = kClassName;
    klass.hCursor = LoadCursorW(nullptr, IDC_HAND);
    klass.hbrBackground = nullptr;
    if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        Log(L"RegisterClassExW(pin control) failed: %lu", GetLastError());
        return false;
    }

    const HWND created = CreateWindowExW(
        WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED,
        kClassName, L"Ledge Pin", WS_POPUP, 0, 0, kPinTabLogicalSize, kPinTabLogicalSize,
        owner_, nullptr, instance_, this);
    if (!created) {
        Log(L"CreateWindowExW(pin control) failed: %lu", GetLastError());
        return false;
    }
    window_ = created;
    hasAppliedFrame_ = false;
    hasAppliedAlpha_ = false;
    // A fresh window starts without WS_EX_TRANSPARENT and unpainted.
    clickThrough_ = false;
    paintedTabWidth_ = -1;
    if (SetLayeredStyle(window_, 0)) {
        appliedAlpha_ = 0;
        hasAppliedAlpha_ = true;
    } else {
        Log(L"SetLayeredWindowAttributes(pin control) failed: %lu", GetLastError());
    }
    EnsureTooltip();
    return true;
}

void PinControl::Update(const RECT& expandedRect, const RECT& workArea, bool rightEdge,
                        bool extended, bool pinned, COLORREF accentColor, UINT dpi,
                        bool outline) {
    const UINT nextDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    const bool visualStyleChanged = pinned_ != pinned || extended_ != extended ||
                                    accentColor_ != accentColor || dpi_ != nextDpi;
    expandedRect_ = expandedRect;
    workArea_ = workArea;
    rightEdge_ = rightEdge;
    pinned_ = pinned;
    extended_ = extended;
    accentColor_ = accentColor;
    dpi_ = nextDpi;
    if (!EnsureWindow()) return;

    const auto frames = PinTabFramesFor(ToPinRect(expandedRect), ToPinRect(workArea),
                                        rightEdge_, dpi_);
    if (!frames) {
        ClearLayout();
        return;
    }
    buttonRect_ = ToRect(frames->button);
    triggerRect_ = ToRect(frames->trigger);
    safeRect_ = ToRect(frames->safe);
    hasLayout_ = true;

    if (visualStyleChanged && HasLiveWindow()) {
        InvalidateRect(window_, nullptr, FALSE);
    }
    SetVisibleTarget(true);
    SetTabTarget(extended_ || pinned_);
    ApplyClickThrough();
    UpdateTooltip();
    ApplyFrameAndAlpha();
    UpdateOutline(outline && pinned_);
}

void PinControl::SetPinned(bool pinned) {
    if (pinned_ == pinned) return;
    pinned_ = pinned;
    UpdateTooltip();
    SetTabTarget(extended_ || pinned_);
    ApplyClickThrough();
    // The ring needs the window frame to draw, so it reappears on the next
    // Update; unpinning removes it now.
    if (!pinned_) HideOutline();
    if (HasLiveWindow()) InvalidateRect(window_, nullptr, FALSE);
}

void PinControl::SetTabTarget(bool extended) {
    const double target = extended ? 1.0 : 0.0;
    if (tabTarget_ == target && (tabClockStarted_ || tabProgress_ == target)) return;
    tabStart_ = tabProgress_;
    tabTarget_ = target;
    tabStartedAt_ = NowSeconds();
    tabClockStarted_ = tabStart_ != tabTarget_;
}

void PinControl::ApplyClickThrough() {
    const bool clickThrough = !(extended_ || pinned_);
    if (!HasLiveWindow() || clickThrough_ == clickThrough) return;
    const LONG_PTR style = GetWindowLongPtrW(window_, GWL_EXSTYLE);
    SetWindowLongPtrW(window_, GWL_EXSTYLE,
                      clickThrough ? (style | WS_EX_TRANSPARENT) : (style & ~WS_EX_TRANSPARENT));
    clickThrough_ = clickThrough;
    if (clickThrough) ClearPointerState(window_, true);
}

LONG PinControl::CurrentTabWidth() const noexcept {
    const double peek = ScalePinLogical(kPinTabLogicalPeek, dpi_);
    const double full = ScalePinLogical(kPinTabLogicalSize - 4, dpi_);
    const double progress = std::clamp(tabProgress_, 0.0, 1.0);
    // The entrance grows the tab out of the window edge instead of fading a
    // finished tab in, as on macOS.
    return static_cast<LONG>(std::lround(std::clamp(visualProgress_, 0.0, 1.0) *
                                         (peek + (full - peek) * progress)));
}

void PinControl::SetVisibleTarget(bool visible) {
    if (!hasLayout_ && visible) visible = false;
    const double target = visible ? 1.0 : 0.0;
    desiredVisible_ = visible;
    if (visible && !presented_ && HasLiveWindow()) {
        presented_ = true;
    }
    if (visualTarget_ == target && visualClockStarted_) return;
    if (!visualClockStarted_ && visualProgress_ == target) {
        visualTarget_ = target;
        if (target <= 0.0 && presented_ && HasLiveWindow()) {
            presented_ = false;
            HideIfVisible(window_);
        }
        return;
    }
    visualStart_ = visualProgress_;
    visualTarget_ = target;
    visualStartedAt_ = NowSeconds();
    visualClockStarted_ = visualStart_ != visualTarget_;
}

void PinControl::ApplyFrameAndAlpha() {
    if (!HasLiveWindow() || !hasLayout_ || !presented_) return;
    const double presence = std::clamp(visualProgress_, 0.0, 1.0);
    const double tab = std::clamp(tabProgress_, 0.0, 1.0);
    const RECT frame = buttonRect_;
    const LONG width = buttonRect_.right - buttonRect_.left;
    const LONG height = buttonRect_.bottom - buttonRect_.top;
    const BYTE alpha = static_cast<BYTE>(std::lround(
        presence * (kPeekAlpha + (255.0 - kPeekAlpha) * tab)));
    // The tab width animates inside a fixed window; repaint only when the
    // drawn width actually changes.
    const LONG tabWidth = CurrentTabWidth();
    if (tabWidth != paintedTabWidth_ && HasVisibleStyle(window_)) {
        InvalidateRect(window_, nullptr, FALSE);
    }
    const bool frameChanged = !hasAppliedFrame_ || !EqualRect(&appliedFrame_, &frame);
    const bool alphaChanged = !hasAppliedAlpha_ || appliedAlpha_ != alpha;
    const bool needsShow = !HasVisibleStyle(window_);
    if (!frameChanged && !alphaChanged && !needsShow) return;

    if (alphaChanged) {
        if (!SetLayeredStyle(window_, alpha)) {
            Log(L"SetLayeredWindowAttributes(pin control) failed: %lu", GetLastError());
            if (needsShow) return;
        } else {
            appliedAlpha_ = alpha;
            hasAppliedAlpha_ = true;
        }
    }

    if (frameChanged || needsShow) {
        UINT flags = SWP_NOACTIVATE;
        if (!frameChanged) flags |= SWP_NOMOVE | SWP_NOSIZE;
        if (needsShow) flags |= SWP_SHOWWINDOW;
        if (!SetWindowPos(window_, HWND_TOPMOST, frame.left, frame.top, width, height, flags)) {
            Log(L"SetWindowPos(pin control) failed: %lu", GetLastError());
            return;
        }
        if (frameChanged) {
            appliedFrame_ = frame;
            hasAppliedFrame_ = true;
        }
        if (needsShow) InvalidateRect(window_, nullptr, FALSE);
    }
}

void PinControl::Tick() {
    if (!HasLiveWindow() || (!visualClockStarted_ && !tabClockStarted_)) return;
    const double now = NowSeconds();
    if (tabClockStarted_) {
        const double normalized = std::clamp((now - tabStartedAt_) / kTabMotionSeconds, 0.0, 1.0);
        tabProgress_ = tabStart_ + (tabTarget_ - tabStart_) *
            ledge::core::animationProgress(ledge::core::AnimationStyle::easeOut, normalized);
        if (normalized >= 1.0) {
            tabProgress_ = tabTarget_;
            tabClockStarted_ = false;
        }
    }
    if (visualClockStarted_) {
        const double duration = visualTarget_ > visualStart_
            ? kEnterDurationSeconds : kExitDurationSeconds;
        const double normalized = std::clamp((now - visualStartedAt_) / duration, 0.0, 1.0);
        const auto style = visualTarget_ > visualStart_
            ? ledge::core::AnimationStyle::easeOut
            : ledge::core::AnimationStyle::easeIn;
        const double eased = ledge::core::animationProgress(style, normalized);
        visualProgress_ = visualStart_ + (visualTarget_ - visualStart_) * eased;
        if (normalized >= 1.0) {
            visualProgress_ = visualTarget_;
            visualClockStarted_ = false;
            if (visualTarget_ <= 0.0) {
                presented_ = false;
                HideIfVisible(window_);
            }
        }
    }
    ApplyFrameAndAlpha();
}

void PinControl::Hide() {
    HideOutline();
    ClearPointerState(HasLiveWindow() ? window_ : nullptr, true);
    desiredVisible_ = false;
    visualStart_ = visualProgress_;
    visualTarget_ = 0.0;
    visualStartedAt_ = NowSeconds();
    visualClockStarted_ = visualStart_ > 0.0;
    if (!visualClockStarted_) {
        visualProgress_ = 0.0;
        presented_ = false;
        if (HasLiveWindow()) HideIfVisible(window_);
    }
}

void PinControl::ClearLayout() noexcept {
    hasLayout_ = false;
    HideOutline();
    buttonRect_ = {};
    safeRect_ = {};
    triggerRect_ = {};
    expandedRect_ = {};
    workArea_ = {};
    desiredVisible_ = false;
    visualProgress_ = 0.0;
    visualStart_ = 0.0;
    visualTarget_ = 0.0;
    visualClockStarted_ = false;
    tabClockStarted_ = false;
    presented_ = false;
    if (HasLiveWindow()) {
        ClearPointerState(window_, true);
        HideIfVisible(window_);
    } else {
        ClearPointerState(nullptr, false);
    }
}

void PinControl::ClearPointerState(HWND window, bool releaseCapture) noexcept {
    const bool redraw = pressed_ || hovered_;
    pressed_ = false;
    hovered_ = false;
    trackingMouse_ = false;
    if (releaseCapture && window != nullptr && GetCapture() == window) {
        ReleaseCapture();
    }
    if (redraw && !windowDestroying_ && window != nullptr && IsWindow(window) != FALSE) {
        InvalidateRect(window, nullptr, FALSE);
    }
}

void PinControl::UpdateTooltip() {
    const std::wstring nextText = pinned_ ? L"取消固定 · 离开窗口仍保持展开"
                                          : L"固定展开 · 不再自动收起";
    const bool textChanged = tooltipText_ != nextText;
    tooltipText_ = nextText;
    if (!EnsureTooltip() || !textChanged) return;
    TOOLINFOW tool{sizeof(tool)};
    tool.uFlags = TTF_IDISHWND;
    tool.hwnd = window_;
    tool.uId = reinterpret_cast<UINT_PTR>(window_);
    tool.lpszText = tooltipText_.data();
    SendMessageW(tooltip_, TTM_UPDATETIPTEXTW, 0, reinterpret_cast<LPARAM>(&tool));
}

double PinControl::NowSeconds() noexcept {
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

void PinControl::PaintTab(HDC dc, const RECT& bounds) const {
    LONG width = CurrentTabWidth();
    LONG height = ScalePinLogical(kPinTabLogicalHeight, dpi_);
    if (width <= 0 || height <= 0) return;
    if (pressed_) {
        // Shrinks toward the window edge, so the press never detaches the tab.
        width = width * 92 / 100;
        height = height * 92 / 100;
    }
    // Stowed at the right edge, the tab hangs on the window's left side and
    // its window side is its right edge.
    const bool windowOnLeft = !rightEdge_;
    const LONG top = (bounds.top + bounds.bottom - height) / 2;
    const RECT tab = windowOnLeft
        ? RECT{bounds.left, top, bounds.left + width, top + height}
        : RECT{bounds.right - width, top, bounds.right, top + height};
    const bool open = extended_ || pinned_;
    COLORREF fill = accentColor_;
    if (open && !pinned_) {
        // Extended but not pinned: a neutral tab with an accent pin, clearly
        // apart from the filled pinned state.
        fill = SystemUsesDarkAppearance() ? Gray(hovered_ ? 0.30 : 0.24)
                                          : Gray(hovered_ ? 1.0 : 0.96);
    }
    const LONG radius = ScalePinLogical(8, dpi_);
    DrawRounded(dc, tab, fill, fill, static_cast<int>(radius * 2));
    // Square on the window side: it grows out of the window rather than
    // floating beside it.
    RECT flat = tab;
    if (windowOnLeft) {
        flat.right = std::min(tab.right, tab.left + radius);
    } else {
        flat.left = std::max(tab.left, tab.right - radius);
    }
    if (HBRUSH brush = CreateSolidBrush(fill)) {
        FillRect(dc, &flat, brush);
        DeleteObject(brush);
    }
    // The pin sits at the centre of the fully extended tab; draw it only once
    // the tab is wide enough to hold its whole head.
    const LONG full = ScalePinLogical(kPinTabLogicalSize - 4, dpi_);
    if (!open || width < full / 2 + ScalePinLogical(7, dpi_)) return;
    const int centerX = static_cast<int>(windowOnLeft ? bounds.left + full / 2
                                                      : bounds.right - full / 2);
    const int centerY = static_cast<int>((bounds.top + bounds.bottom) / 2 - ScalePinLogical(2, dpi_));
    const COLORREF icon = !pinned_ ? accentColor_
        : IsLightColor(accentColor_) ? MixColor(RGB(0, 0, 0), accentColor_, 75)
                                     : RGB(255, 255, 255);
    DrawPinGlyph(dc, centerX, centerY, dpi_, icon);
}

void PinControl::UpdateOutline(bool wanted) {
    outlineWanted_ = wanted;
    if (!wanted || !hasLayout_) {
        HideOutline();
        return;
    }
    if (outline_ != nullptr && IsWindow(outline_) == FALSE) outline_ = nullptr;
    if (outline_ == nullptr) {
        WNDCLASSEXW klass{sizeof(WNDCLASSEXW)};
        klass.hInstance = instance_;
        klass.lpfnWndProc = &PinControl::OutlineWindowProc;
        klass.lpszClassName = kOutlineClassName;
        if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
            Log(L"RegisterClassExW(pin outline) failed: %lu", GetLastError());
            return;
        }
        // Input-transparent: the ring only draws and never takes a click.
        outline_ = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT,
            kOutlineClassName, L"Ledge Pin Outline", WS_POPUP, 0, 0, 0, 0,
            owner_, nullptr, instance_, this);
        if (outline_ == nullptr) {
            Log(L"CreateWindowExW(pin outline) failed: %lu", GetLastError());
            return;
        }
        if (!SetLayeredStyle(outline_, 255)) {
            Log(L"SetLayeredWindowAttributes(pin outline) failed: %lu", GetLastError());
        }
        outlineFrame_ = {};
    }

    const LONG inset = ScalePinLogical(kOutlineLogicalWidth, dpi_);
    RECT frame = expandedRect_;
    InflateRect(&frame, inset, inset);
    const bool restyled = outlineColor_ != accentColor_ || outlineDpi_ != dpi_;
    outlineColor_ = accentColor_;
    outlineDpi_ = dpi_;
    const bool moved = EqualRect(&frame, &outlineFrame_) == FALSE;
    const bool hidden = !HasVisibleStyle(outline_);
    if (moved || hidden) {
        UINT flags = SWP_NOACTIVATE;
        if (hidden) flags |= SWP_SHOWWINDOW;
        if (!SetWindowPos(outline_, HWND_TOPMOST, frame.left, frame.top,
                          frame.right - frame.left, frame.bottom - frame.top, flags)) {
            Log(L"SetWindowPos(pin outline) failed: %lu", GetLastError());
            return;
        }
        outlineFrame_ = frame;
    }
    if (moved || hidden || restyled) InvalidateRect(outline_, nullptr, FALSE);
}

void PinControl::HideOutline() noexcept {
    if (outline_ != nullptr && IsWindow(outline_) != FALSE) HideIfVisible(outline_);
    outlineFrame_ = {};
}

void PinControl::PaintOutline(HWND window, HDC dc) const {
    RECT bounds{};
    GetClientRect(window, &bounds);
    if (HBRUSH key = CreateSolidBrush(kTransparentKey)) {
        FillRect(dc, &bounds, key);
        DeleteObject(key);
    }
    const int width = static_cast<int>(std::max(1L, ScalePinLogical(kOutlineLogicalWidth, outlineDpi_)));
    const int diameter = static_cast<int>(2 * ScalePinLogical(kOutlineLogicalRadius, outlineDpi_));
    HPEN pen = CreatePen(PS_INSIDEFRAME, width, outlineColor_);
    if (pen == nullptr) return;
    const HGDIOBJ oldPen = SelectObject(dc, pen);
    const HGDIOBJ oldBrush = SelectObject(dc, GetStockObject(HOLLOW_BRUSH));
    RoundRect(dc, bounds.left, bounds.top, bounds.right, bounds.bottom, diameter, diameter);
    SelectObject(dc, oldBrush);
    SelectObject(dc, oldPen);
    DeleteObject(pen);
}

LRESULT CALLBACK PinControl::OutlineWindowProc(HWND window, UINT message, WPARAM wParam,
                                               LPARAM lParam) {
    auto* self = reinterpret_cast<PinControl*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    switch (message) {
        case WM_NCCREATE: {
            const auto* create = reinterpret_cast<CREATESTRUCTW*>(lParam);
            SetWindowLongPtrW(window, GWLP_USERDATA,
                              reinterpret_cast<LONG_PTR>(create->lpCreateParams));
            break;
        }
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_NCHITTEST:
            return HTTRANSPARENT;
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            HDC dc = BeginPaint(window, &paint);
            if (self != nullptr) self->PaintOutline(window, dc);
            EndPaint(window, &paint);
            return 0;
        }
        case WM_NCDESTROY:
            if (self != nullptr && self->outline_ == window) self->outline_ = nullptr;
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            break;
        default:
            break;
    }
    return DefWindowProcW(window, message, wParam, lParam);
}

void PinControl::Destroy() {
    visualClockStarted_ = false;
    tabClockStarted_ = false;
    if (outline_ && IsWindow(outline_)) DestroyWindow(outline_);
    outline_ = nullptr;
    outlineWanted_ = false;
    initialized_ = false;
    onToggle_ = {};
    if (tooltip_ && IsWindow(tooltip_)) {
        DestroyWindow(tooltip_);
    }
    tooltip_ = nullptr;
    const HWND liveWindow = HasLiveWindow() ? window_ : nullptr;
    ClearPointerState(liveWindow, true);
    if (liveWindow != nullptr) {
        DestroyWindow(liveWindow);
    }
    window_ = nullptr;
    windowDestroying_ = false;
    owner_ = nullptr;
    instance_ = nullptr;
    threadId_ = 0;
    ownerThreadId_ = 0;
    ownerProcessId_ = 0;
    presented_ = false;
    hasLayout_ = false;
    hasAppliedFrame_ = false;
    hasAppliedAlpha_ = false;
}

LRESULT CALLBACK PinControl::WindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    auto* self = reinterpret_cast<PinControl*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto* create = reinterpret_cast<CREATESTRUCTW*>(lParam);
        self = static_cast<PinControl*>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    return self ? self->HandleMessage(window, message, wParam, lParam)
                : DefWindowProcW(window, message, wParam, lParam);
}

LRESULT PinControl::HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    switch (message) {
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_DPICHANGED: {
            const UINT nextDpi = HIWORD(wParam);
            if (nextDpi != 0 && nextDpi != dpi_ && hasLayout_) {
                // The controller will normally reflow on its next tick. Keep
                // this control correct immediately when Windows moves it
                // across monitors with different DPI.
                Update(expandedRect_, workArea_, rightEdge_, extended_, pinned_,
                       accentColor_, nextDpi, outlineWanted_);
            }
            return 0;
        }
        case WM_MOUSEMOVE: {
            POINT point{static_cast<LONG>(static_cast<SHORT>(LOWORD(lParam))),
                        static_cast<LONG>(static_cast<SHORT>(HIWORD(lParam)))};
            RECT client{};
            GetClientRect(window, &client);
            const bool hovered = PtInRect(&client, point) != FALSE;
            const bool hoverChanged = hovered_ != hovered;
            hovered_ = hovered;
            if (!trackingMouse_) {
                TRACKMOUSEEVENT tracking{sizeof(tracking), TME_LEAVE, window, 0};
                // A refused registration leaves the flag false so the next move retries;
                // recording it as tracked would wait forever for a WM_MOUSELEAVE.
                trackingMouse_ = TrackMouseEvent(&tracking) != FALSE;
            }
            if (hoverChanged) InvalidateRect(window, nullptr, FALSE);
            return 0;
        }
        case WM_MOUSELEAVE: {
            const bool hoverChanged = hovered_;
            hovered_ = false;
            trackingMouse_ = false;
            if (hoverChanged) InvalidateRect(window, nullptr, FALSE);
            return 0;
        }
        case WM_LBUTTONDOWN: {
            const bool wasPressed = pressed_;
            pressed_ = true;
            SetCapture(window);
            if (GetCapture() != window) {
                pressed_ = false;
                Log(L"Pin control failed to acquire mouse capture for HWND %p", window);
                if (wasPressed) InvalidateRect(window, nullptr, FALSE);
                return 0;
            }
            if (!wasPressed) InvalidateRect(window, nullptr, FALSE);
            return 0;
        }
        case WM_LBUTTONUP:
        {
            const bool wasPressed = pressed_;
            POINT point{};
            RECT client{};
            const bool inside = GetCursorPos(&point) != FALSE &&
                ScreenToClient(window, &point) != FALSE &&
                GetClientRect(window, &client) != FALSE &&
                PtInRect(&client, point) != FALSE;
            ToggleHandler onToggle;
            if (wasPressed && inside && onToggle_) onToggle = onToggle_;
            const bool wasHovered = hovered_;
            ClearPointerState(window, true);
            if (inside && !windowDestroying_ && IsWindow(window) != FALSE) {
                hovered_ = true;
                TRACKMOUSEEVENT tracking{sizeof(tracking), TME_LEAVE, window, 0};
                if (TrackMouseEvent(&tracking) != FALSE) trackingMouse_ = true;
                if (!wasHovered) InvalidateRect(window, nullptr, FALSE);
            }
            if (onToggle) onToggle();
            return 0;
        }
        case WM_CAPTURECHANGED:
            ClearPointerState(window, false);
            return 0;
        case WM_CANCELMODE:
            ClearPointerState(window, true);
            return 0;
        case WM_NCHITTEST:
            return HTCLIENT;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            HDC dc = BeginPaint(window, &paint);
            RECT bounds{};
            GetClientRect(window, &bounds);
            HBRUSH transparent = CreateSolidBrush(kTransparentKey);
            FillRect(dc, &bounds, transparent);
            DeleteObject(transparent);

            paintedTabWidth_ = CurrentTabWidth();
            PaintTab(dc, bounds);
            EndPaint(window, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_DESTROY:
            if (window_ == window) {
                windowDestroying_ = true;
                presented_ = false;
                ClearPointerState(window, true);
            }
            return DefWindowProcW(window, message, wParam, lParam);
        case WM_NCDESTROY:
            if (window_ == window) {
                windowDestroying_ = true;
                ClearPointerState(window, true);
                window_ = nullptr;
                tooltip_ = nullptr;
                presented_ = false;
                visualClockStarted_ = false;
                tabClockStarted_ = false;
                clickThrough_ = false;
                visualProgress_ = visualStart_ = visualTarget_ = 0.0;
                hasAppliedFrame_ = false;
                hasAppliedAlpha_ = false;
                windowDestroying_ = false;
            }
            if (initialized_) {
                Log(L"Pin control HWND %p was destroyed; Update will recreate it", window);
            }
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            return DefWindowProcW(window, message, wParam, lParam);
        default:
            return DefWindowProcW(window, message, wParam, lParam);
    }
}

} // namespace ledge::native

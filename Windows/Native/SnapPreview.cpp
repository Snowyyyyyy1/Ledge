#include "SnapPreview.h"

#include "Log.h"

#include "ledge/core.hpp"

#include <algorithm>
#include <cmath>

namespace ledge::native {
namespace {
constexpr wchar_t kClassName[] = L"LedgeNativeSnapPreview";
constexpr wchar_t kInstanceProperty[] = L"LedgeNativeSnapPreview.Instance";
constexpr COLORREF kTransparentKey = RGB(255, 0, 255);
constexpr LONG kLogicalWidth = 22;
constexpr LONG kLogicalRailWidth = 4;
constexpr LONG kLogicalTargetInset = 1;
constexpr LONG kLogicalVerticalInset = 8;
constexpr LONG kLogicalMinimumHeight = 48;
constexpr LONG kLogicalTravel = 8;
constexpr double kEnterDurationSeconds = 0.12;
constexpr double kExitDurationSeconds = 0.10;

LONG ScaleLogical(LONG value, UINT dpi) noexcept {
    const UINT effectiveDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    return std::max<LONG>(1, MulDiv(value, static_cast<int>(effectiveDpi),
                                    USER_DEFAULT_SCREEN_DPI));
}

LONG ClampCoordinate(LONG value, LONG minimum, LONG maximum) noexcept {
    return std::max(minimum, std::min(value, maximum));
}

RECT BlendRect(const RECT& source, const RECT& target, double progress) noexcept {
    const auto blend = [progress](LONG from, LONG to) {
        return static_cast<LONG>(std::lround(static_cast<double>(from) +
                                             (static_cast<double>(to) - from) * progress));
    };
    RECT result{
        blend(source.left, target.left),
        blend(source.top, target.top),
        blend(source.right, target.right),
        blend(source.bottom, target.bottom),
    };
    result.right = std::max(result.right, result.left + 1);
    result.bottom = std::max(result.bottom, result.top + 1);
    return result;
}

void SetLayeredStyle(HWND window, BYTE opacity) noexcept {
    if (!window) return;
    SetLayeredWindowAttributes(window, kTransparentKey, opacity,
                               LWA_COLORKEY | LWA_ALPHA);
}

COLORREF MixColor(COLORREF base, COLORREF overlay, int overlayPercent) noexcept {
    const int amount = std::clamp(overlayPercent, 0, 100);
    const auto mix = [amount](BYTE from, BYTE to) {
        return static_cast<BYTE>(std::clamp(
            static_cast<int>(std::lround(from + (to - from) * (amount / 100.0))),
            0, 255));
    };
    return RGB(mix(GetRValue(base), GetRValue(overlay)),
               mix(GetGValue(base), GetGValue(overlay)),
               mix(GetBValue(base), GetBValue(overlay)));
}

void DrawRounded(HDC dc, const RECT& bounds, COLORREF fill, COLORREF border,
                 int radius) noexcept {
    const int width = std::max<LONG>(0, bounds.right - bounds.left);
    const int height = std::max<LONG>(0, bounds.bottom - bounds.top);
    if (width == 0 || height == 0) return;

    HBRUSH brush = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, 1, border);
    if (!brush || !pen) {
        if (brush) DeleteObject(brush);
        if (pen) DeleteObject(pen);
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
} // namespace

SnapPreview::~SnapPreview() {
    Destroy();
}

bool SnapPreview::Create(HINSTANCE instance, HWND owner) {
    if (initialized_) return EnsureWindow();
    if (!instance) {
        Log(L"Cannot create snap preview without an instance handle");
        return false;
    }

    const DWORD threadId = GetCurrentThreadId();
    DWORD ownerThreadId = 0;
    DWORD ownerProcessId = 0;
    if (owner) {
        ownerThreadId = GetWindowThreadProcessId(owner, &ownerProcessId);
        if (ownerThreadId == 0 || ownerProcessId != GetCurrentProcessId() ||
            ownerThreadId != threadId) {
            Log(L"Cannot create snap preview with an invalid owner %p", owner);
            return false;
        }
    }

    instance_ = instance;
    owner_ = owner;
    threadId_ = threadId;
    ownerThreadId_ = ownerThreadId;
    ownerProcessId_ = ownerProcessId;
    initialized_ = true;
    return EnsureWindow();
}

bool SnapPreview::EnsureWindow() {
    if (!initialized_ || GetCurrentThreadId() != threadId_) return false;
    if (windowDestroying_) return false;
    if (window_ && HasLiveWindow()) return true;

    if (window_ && IsWindow(window_)) {
        const HANDLE marker = GetPropW(window_, kInstanceProperty);
        if (marker == reinterpret_cast<HANDLE>(this)) {
            SetWindowLongPtrW(window_, GWLP_USERDATA, 0);
            RemovePropW(window_, kInstanceProperty);
            DestroyWindow(window_);
        }
    }
    window_ = nullptr;
    // A recreated HWND must start from a clean visual state. Otherwise a
    // prior exiting phase can suppress the first Show() forever because the
    // new window inherits a hidden phase and stale animation frames.
    ResetVisualState();

    WNDCLASSEXW klass{sizeof(WNDCLASSEXW)};
    klass.hInstance = instance_;
    klass.lpfnWndProc = &SnapPreview::WindowProc;
    klass.lpszClassName = kClassName;
    klass.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    klass.hbrBackground = nullptr;
    if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        Log(L"RegisterClassExW(snap preview) failed: %lu", GetLastError());
        return false;
    }

    const HWND created = CreateWindowExW(
        WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED |
            WS_EX_TRANSPARENT,
        kClassName,
        L"Ledge snap preview",
        WS_POPUP,
        0,
        0,
        1,
        1,
        owner_,
        nullptr,
        instance_,
        this);
    if (!created) {
        Log(L"CreateWindowExW(snap preview) failed: %lu", GetLastError());
        return false;
    }

    window_ = created;
    SetLayeredStyle(window_, 0);
    return true;
}

bool SnapPreview::HasLiveWindow() const noexcept {
    return !windowDestroying_ && window_ && IsWindow(window_) &&
           GetWindowLongPtrW(window_, GWLP_USERDATA) == reinterpret_cast<LONG_PTR>(this) &&
           reinterpret_cast<const void*>(GetPropW(window_, kInstanceProperty)) ==
               static_cast<const void*>(this);
}

void SnapPreview::ResetVisualState() noexcept {
    targetFrame_ = {};
    currentFrame_ = {};
    animationStartFrame_ = {};
    workArea_ = {};
    rightEdge_ = false;
    dpi_ = USER_DEFAULT_SCREEN_DPI;
    animationStartOpacity_ = 0;
    animationTargetOpacity_ = 242;
    currentOpacity_ = 0;
    appliedFrame_ = {};
    appliedOpacity_ = 0;
    animationStartedAt_ = 0.0;
    phase_ = Phase::hidden;
}

RECT SnapPreview::BuildFrame(const RECT& windowFrame, const RECT& workArea,
                             bool rightEdge, UINT dpi) noexcept {
    RECT result{};
    if (workArea.right <= workArea.left || workArea.bottom <= workArea.top) return result;

    const LONG workWidth = workArea.right - workArea.left;
    const LONG workHeight = workArea.bottom - workArea.top;
    const LONG width = std::min(ScaleLogical(kLogicalWidth, dpi), workWidth);
    LONG height = windowFrame.bottom - windowFrame.top;
    height = std::max(height, ScaleLogical(kLogicalMinimumHeight, dpi));
    height = std::min(height, workHeight);
    const LONG top = ClampCoordinate(windowFrame.top, workArea.top,
                                     workArea.bottom - height);
    const LONG left = rightEdge ? workArea.right - width : workArea.left;

    result.left = left;
    result.top = top;
    result.right = left + width;
    result.bottom = top + height;
    return result;
}

RECT SnapPreview::OffsetOutside(const RECT& frame, const RECT& workArea,
                                bool rightEdge, UINT dpi) noexcept {
    RECT result = frame;
    const LONG travel = ScaleLogical(kLogicalTravel, dpi);
    if (rightEdge) {
        result.left += travel;
        result.right += travel;
    } else {
        result.left -= travel;
        result.right -= travel;
    }
    const LONG minLeft = workArea.left - travel;
    const LONG maxLeft = workArea.right - (frame.right - frame.left) + travel;
    result.left = ClampCoordinate(result.left, minLeft, maxLeft);
    result.right = result.left + (frame.right - frame.left);
    return result;
}

double SnapPreview::NowSeconds() noexcept {
    static const LONGLONG frequency = [] {
        LARGE_INTEGER value{};
        return QueryPerformanceFrequency(&value) && value.QuadPart > 0
            ? value.QuadPart
            : 1LL;
    }();
    LARGE_INTEGER counter{};
    if (QueryPerformanceCounter(&counter)) {
        return static_cast<double>(counter.QuadPart) /
               static_cast<double>(frequency);
    }
    return static_cast<double>(GetTickCount64()) / 1000.0;
}

bool SnapPreview::Show(const RECT& windowFrame, const RECT& workArea, bool rightEdge,
                       UINT dpi, COLORREF accent) {
    if (!EnsureWindow()) return false;

    const UINT effectiveDpi = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    const RECT nextFrame = BuildFrame(windowFrame, workArea, rightEdge, effectiveDpi);
    if (nextFrame.right <= nextFrame.left || nextFrame.bottom <= nextFrame.top) {
        Hide();
        return false;
    }

    const bool targetChanged = targetFrame_.left != nextFrame.left ||
                               targetFrame_.top != nextFrame.top ||
                               targetFrame_.right != nextFrame.right ||
                               targetFrame_.bottom != nextFrame.bottom ||
                               rightEdge_ != rightEdge || dpi_ != effectiveDpi;
    const bool edgeChanged = rightEdge_ != rightEdge;
    // Show runs on every drag sample. Paint only when the pixels can differ:
    // ApplyFrame repaints moved or newly shown frames, and an accent or DPI
    // change repaints in place.
    const bool repaintInPlace = accent_ != accent || dpi_ != effectiveDpi;
    accent_ = accent;
    workArea_ = workArea;
    rightEdge_ = rightEdge;
    dpi_ = effectiveDpi;
    if (repaintInPlace && HasLiveWindow()) InvalidateRect(window_, nullptr, FALSE);

    if (phase_ == Phase::hidden) {
        targetFrame_ = nextFrame;
        animationStartFrame_ = OffsetOutside(nextFrame, workArea_, rightEdge_, dpi_);
        currentFrame_ = animationStartFrame_;
        animationStartOpacity_ = 0;
        animationTargetOpacity_ = 242;
        currentOpacity_ = 0;
        animationStartedAt_ = NowSeconds();
        phase_ = Phase::entering;
        return ApplyFrame(currentFrame_, animationStartOpacity_, true);
    }

    if (phase_ == Phase::entering) {
        if (edgeChanged) {
            // A new edge is a new visual target on macOS: re-enter from just
            // outside that edge instead of teleporting a visible hint across
            // the desktop while the user is still dragging.
            targetFrame_ = nextFrame;
            animationStartFrame_ = OffsetOutside(nextFrame, workArea, rightEdge, effectiveDpi);
            currentFrame_ = animationStartFrame_;
            animationStartOpacity_ = 0;
            animationTargetOpacity_ = 242;
            currentOpacity_ = 0;
            animationStartedAt_ = NowSeconds();
            return ApplyFrame(currentFrame_, currentOpacity_, true);
        }
        if (!targetChanged) return true;

        // The drag sampler can move the target on every tick. Keep the
        // enter transition's opacity clock, but follow the latest geometry
        // directly instead of restarting a second animation on every sample.
        targetFrame_ = nextFrame;
        currentFrame_ = nextFrame;
        animationStartFrame_ = nextFrame;
        return ApplyFrame(currentFrame_, currentOpacity_, true);
    }

    if (phase_ == Phase::exiting) {
        targetFrame_ = nextFrame;
        if (edgeChanged) {
            // Changing edges while an exit is in flight is the same visual
            // transition as a fresh macOS preview: do not carry the old edge's
            // visible pixels across the desktop. Re-enter from just outside
            // the new edge and restart the short enter fade.
            animationStartFrame_ = OffsetOutside(nextFrame, workArea, rightEdge, effectiveDpi);
            animationStartOpacity_ = 0;
            currentFrame_ = animationStartFrame_;
            currentOpacity_ = 0;
        } else {
            // Re-enter from the frame/opacity currently on screen. This keeps
            // same-edge interruption continuous while the drag sampler runs.
            animationStartFrame_ = currentFrame_;
            animationStartOpacity_ = currentOpacity_;
        }
        animationTargetOpacity_ = 242;
        animationStartedAt_ = NowSeconds();
        phase_ = Phase::entering;
        return ApplyFrame(currentFrame_, currentOpacity_, true);
    }

    if (targetChanged) {
        if (edgeChanged) {
            targetFrame_ = nextFrame;
            animationStartFrame_ = OffsetOutside(nextFrame, workArea, rightEdge, effectiveDpi);
            currentFrame_ = animationStartFrame_;
            animationStartOpacity_ = 0;
            animationTargetOpacity_ = 242;
            currentOpacity_ = 0;
            animationStartedAt_ = NowSeconds();
            phase_ = Phase::entering;
            return ApplyFrame(currentFrame_, currentOpacity_, true);
        }
        // Once visible, the preview is a direct-follow surface. The window
        // moves with the sampler; no chained 100 ms transitions may build up
        // behind a live drag.
        targetFrame_ = nextFrame;
        currentFrame_ = nextFrame;
        animationStartFrame_ = nextFrame;
        animationStartOpacity_ = 242;
        animationTargetOpacity_ = 242;
        currentOpacity_ = 242;
        animationStartedAt_ = 0.0;
        phase_ = Phase::following;
        if (!ApplyFrame(currentFrame_, currentOpacity_, true)) return false;
    }
    return true;
}

void SnapPreview::Hide() {
    if (phase_ == Phase::hidden) {
        if (HasLiveWindow() && IsWindowVisible(window_)) ShowWindow(window_, SW_HIDE);
        return;
    }
    if (phase_ == Phase::exiting) return;

    targetFrame_ = OffsetOutside(currentFrame_, workArea_, rightEdge_, dpi_);
    animationStartFrame_ = currentFrame_;
    animationStartOpacity_ = currentOpacity_;
    animationTargetOpacity_ = 0;
    animationStartedAt_ = NowSeconds();
    phase_ = Phase::exiting;
}

bool SnapPreview::ApplyFrame(const RECT& frame, BYTE opacity, bool show) {
    if (!HasLiveWindow()) {
        ResetVisualState();
        return false;
    }
    // Tick and Show call this on every 8 ms drag sample. Insert into the
    // topmost band once, when the preview appears: re-asserting HWND_TOPMOST
    // on each sample churns the z-order of everything beneath it.
    const bool visible = IsWindowVisible(window_) != FALSE;
    const bool frameChanged = !EqualRect(&frame, &appliedFrame_);
    if (frameChanged || (show && !visible)) {
        const UINT flags = SWP_NOACTIVATE | SWP_NOOWNERZORDER |
                           (visible ? SWP_NOZORDER : 0) |
                           (show ? SWP_SHOWWINDOW : 0);
        if (!SetWindowPos(window_, HWND_TOPMOST, frame.left, frame.top,
                          frame.right - frame.left, frame.bottom - frame.top, flags)) {
            Log(L"SetWindowPos(snap preview) failed: %lu", GetLastError());
            ShowWindow(window_, SW_HIDE);
            ResetVisualState();
            return false;
        }
        appliedFrame_ = frame;
    }
    if (opacity != appliedOpacity_ || !visible) {
        SetLayeredStyle(window_, opacity);
        appliedOpacity_ = opacity;
    }
    currentOpacity_ = opacity;
    if (frameChanged || !visible) InvalidateRect(window_, nullptr, FALSE);
    return true;
}

void SnapPreview::Tick() {
    if (!HasLiveWindow() || phase_ == Phase::hidden) return;
    if (phase_ == Phase::following && animationStartedAt_ <= 0.0) return;

    const double duration = phase_ == Phase::entering
        ? kEnterDurationSeconds
        : kExitDurationSeconds;
    const double normalized = std::clamp((NowSeconds() - animationStartedAt_) / duration,
                                         0.0, 1.0);
    const auto style = phase_ == Phase::exiting
        ? ledge::core::AnimationStyle::easeIn
        : ledge::core::AnimationStyle::easeOut;
    const double progress = ledge::core::animationProgress(
        style, normalized);
    currentFrame_ = BlendRect(animationStartFrame_, targetFrame_, progress);
    const BYTE opacity = static_cast<BYTE>(std::lround(
        static_cast<double>(animationStartOpacity_) +
        (static_cast<double>(animationTargetOpacity_) - animationStartOpacity_) * progress));
    if (!ApplyFrame(currentFrame_, opacity, phase_ != Phase::exiting || normalized < 1.0)) {
        return;
    }

    if (normalized < 1.0) return;
    currentFrame_ = targetFrame_;
    if (phase_ == Phase::exiting) {
        SetLayeredStyle(window_, 0);
        appliedOpacity_ = 0;
        currentOpacity_ = 0;
        ShowWindow(window_, SW_HIDE);
        phase_ = Phase::hidden;
        return;
    }
    animationStartOpacity_ = animationTargetOpacity_;
    phase_ = Phase::following;
    animationStartedAt_ = 0.0;
}

void SnapPreview::Destroy() {
    if (!initialized_ || GetCurrentThreadId() != threadId_) return;
    if (window_ && IsWindow(window_) &&
        GetWindowLongPtrW(window_, GWLP_USERDATA) == reinterpret_cast<LONG_PTR>(this)) {
        SetWindowLongPtrW(window_, GWLP_USERDATA, 0);
        RemovePropW(window_, kInstanceProperty);
        windowDestroying_ = true;
        DestroyWindow(window_);
        windowDestroying_ = false;
    }
    window_ = nullptr;
    ResetVisualState();
    initialized_ = false;
}

LRESULT CALLBACK SnapPreview::WindowProc(HWND window, UINT message, WPARAM wParam,
                                         LPARAM lParam) {
    auto* self = reinterpret_cast<SnapPreview*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lParam);
        self = static_cast<SnapPreview*>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        SetPropW(window, kInstanceProperty, reinterpret_cast<HANDLE>(self));
    }
    return self ? self->HandleMessage(window, message, wParam, lParam)
                : DefWindowProcW(window, message, wParam, lParam);
}

LRESULT SnapPreview::HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    switch (message) {
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_NCHITTEST:
            return HTTRANSPARENT;
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            const HDC dc = BeginPaint(window, &paint);
            RECT client{};
            GetClientRect(window, &client);
            HBRUSH transparent = CreateSolidBrush(kTransparentKey);
            if (transparent) {
                FillRect(dc, &client, transparent);
                DeleteObject(transparent);
            }
            const UINT dpi = dpi_ == 0 ? USER_DEFAULT_SCREEN_DPI : dpi_;
            const LONG width = client.right - client.left;
            const LONG height = client.bottom - client.top;
            const LONG railWidth = std::clamp<LONG>(
                ScaleLogical(kLogicalRailWidth, dpi), 1L, std::max<LONG>(1L, width));
            const LONG verticalInset = std::min<LONG>(
                ScaleLogical(kLogicalVerticalInset, dpi), std::max<LONG>(0L, height / 2));
            const LONG targetInset = ScaleLogical(kLogicalTargetInset, dpi);
            RECT target{
                client.left, client.top + verticalInset,
                client.right, client.bottom - verticalInset,
            };
            if (rightEdge_) {
                target.left = client.left;
                target.right = std::max(target.left + 1L, client.right - railWidth + targetInset);
            } else {
                target.left = std::min(client.right - 1L, client.left + railWidth - targetInset);
                target.right = client.right;
            }
            const COLORREF systemSurface = GetSysColor(COLOR_3DFACE);
            const COLORREF targetFill = MixColor(systemSurface, accent_, 24);
            const COLORREF targetBorder = MixColor(systemSurface, accent_, 72);
            DrawRounded(dc, target, targetFill, targetBorder,
                        ScaleLogical(8, dpi));

            RECT rail{client.left, client.top, client.right, client.bottom};
            if (rightEdge_) {
                rail.left = client.right - railWidth;
            } else {
                rail.right = client.left + railWidth;
            }
            DrawRounded(dc, rail, accent_, accent_, ScaleLogical(3, dpi));
            EndPaint(window, &paint);
            return 0;
        }
        case WM_NCDESTROY:
            RemovePropW(window, kInstanceProperty);
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            if (window_ == window) {
                window_ = nullptr;
                ResetVisualState();
            }
            break;
        default:
            break;
    }
    return DefWindowProcW(window, message, wParam, lParam);
}

} // namespace ledge::native

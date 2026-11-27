#pragma once

#include <windows.h>

#include <optional>

#include "ledge/icon_tint.hpp"

#include <functional>
#include <string>

#include "AppConfig.h"

namespace ledge::native {

// Windows "apps use dark theme". Shared by the edge surfaces that draw their
// own fills (indicator, pin tab).
bool SystemUsesDarkAppearance() noexcept;
void InvalidateSystemDarkAppearanceCache() noexcept;

class EdgeIndicator final {
public:
    using RestoreHandler = std::function<void()>;
    using HoverHandler = std::function<void(bool entering)>;
    using PointerExitedHandler = std::function<void()>;
    using ContextMenuHandler = std::function<void(POINT screenPoint)>;
    using DestroyedHandler = std::function<void()>;

    ~EdgeIndicator();

    bool Create(HINSTANCE instance, HWND owner, RestoreHandler onRestore, HoverHandler onHover,
                ContextMenuHandler onContextMenu,
                PointerExitedHandler onPointerExited = {});
    bool Show(const RECT& targetRect, const RECT& workArea, bool rightEdge,
              UINT dpi = USER_DEFAULT_SCREEN_DPI);
    void ApplyAppearance(const AppConfig& config);
    // The macOS indicator is an identity surface, not only a Ledge button.
    // Keep the target executable's icon on the edge so several windows remain
    // distinguishable before the user opens the tray menu.
    void SetAppIdentity(const std::string& imagePath);
    // Resolve the same cached, theme-aware App accent used by a managed
    // indicator. This is also used by the first snap preview, before a
    // WindowController exists for the dragged window.
    static COLORREF AppAccentColor(const std::wstring& imagePath);
    void SetStackLayout(int index, int count);
    void SetStackIndex(int index);
    void SetSegment(LONG top, LONG height);
    void ClearSegment();
    void SetOrdinal(int ordinal);
    void SetPinned(bool pinned);
    void RefreshHoverState();
    bool IsPointInVisibleRegion(POINT screenPoint) const;
    void Tick();
    bool NeedsFastTick() const noexcept { return visualClockStarted_; }
    // The indicator window and its controller are both owned by the UI
    // thread. The handler only records recovery work; it must not recreate a
    // window from WM_NCDESTROY.
    void SetWindowDestroyedHandler(DestroyedHandler handler);
    COLORREF accentColor() const { return accentColor_; }
    void Hide();
    void Destroy();
    HWND hwnd() const { return window_; }

private:
    static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam);
    LRESULT HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam);

    bool EnsureWindow();
    bool HasLiveWindow() const noexcept;
    void RefreshIconAccentColor();
    bool HitTestVisibleRegion(POINT screenPoint) const;

    HINSTANCE instance_ = nullptr;
    HWND window_ = nullptr;
    HWND owner_ = nullptr;
    DWORD threadId_ = 0;
    DWORD ownerThreadId_ = 0;
    DWORD ownerProcessId_ = 0;
    bool initialized_ = false;
    bool windowDestroying_ = false;
    RestoreHandler onRestore_;
    HoverHandler onHover_;
    PointerExitedHandler onPointerExited_;
    ContextMenuHandler onContextMenu_;
    DestroyedHandler onDestroyed_;
    bool trackingMouse_ = false;
    bool hovered_ = false;
    bool pressed_ = false;
    bool pinned_ = false;
    int stackIndex_ = 0;
    int stackCount_ = 1;
    RECT targetRect_{};
    RECT workArea_{};
    bool rightEdge_ = true;
    UINT dpi_ = USER_DEFAULT_SCREEN_DPI;
    bool hasSegment_ = false;
    LONG segmentTop_ = 0;
    LONG segmentHeight_ = 0;
    int ordinal_ = 0;
    bool showTab_ = true;
    BYTE opacity_ = 255;
    LONG iconSizeLogical_ = 32;
    // Kept only so older in-memory/config payloads remain representable. The
    // default indicator surface no longer draws or hit-tests a rail.
    LONG railWidthLogical_ = 3;
    COLORREF accentColor_ = RGB(10, 132, 255);
    AppConfig appearanceConfig_;
    std::wstring appImagePath_;
    // The seed keeps only "what colour is this app"; the lightness that
    // reaches the screen is recomputed per appearance in
    // RefreshIconAccentColor(). Storing a resolved COLORREF instead would bake
    // one appearance in at load time.
    std::optional<ledge::core::IconTint> iconTint_;
    COLORREF iconAccentColor_ = RGB(10, 132, 255);
    bool hasIconAccentColor_ = false;
    bool hasAppearance_ = false;
    bool darkAppearance_ = false;
    bool usesCustomColor_ = false;
    HICON appIcon_ = nullptr;

    // macOS transitions the indicator appearance over ~140 ms. Keep the
    // visual state separate from the logical hover/pin state so a quick
    // pointer reversal does not produce a hard jump.
    double visualProgress_ = 0.0;
    double visualStart_ = 0.0;
    double visualTarget_ = 0.0;
    double visualStartedAt_ = 0.0;
    bool visualClockStarted_ = false;

    bool ApplyLayout(bool show);
    void SetVisualTarget(bool active);
    static double NowSeconds() noexcept;
};

}

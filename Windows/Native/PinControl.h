#pragma once

#include <windows.h>

#include <functional>
#include <string>

namespace ledge::native {

// The pin is a tab hung on the expanded window's outer edge, matching the
// macOS PinControlPanel. A 7 px accent strip shows for the whole expansion;
// it extends with a pin when the pointer reaches the trigger and stays
// extended, filled with the accent, while pinned. Keeping it independent from
// the indicator means the indicator remains the stable expand/collapse entry.
// An optional outline window rings a pinned window in the same accent.
class PinControl final {
public:
    using ToggleHandler = std::function<void()>;

    ~PinControl();

    bool Create(HINSTANCE instance, HWND owner, ToggleHandler onToggle);
    // Presents the tab beside `expandedRect`. `extended` is the pointer
    // reaching the trigger; a pinned tab stays extended on its own. `outline`
    // is the pinned-window ring setting; the ring shows only while pinned.
    void Update(const RECT& expandedRect, const RECT& workArea, bool rightEdge,
                bool extended, bool pinned, COLORREF accentColor,
                UINT dpi = USER_DEFAULT_SCREEN_DPI, bool outline = false);
    void SetPinned(bool pinned);
    void Tick();
    bool NeedsFastTick() const noexcept { return visualClockStarted_ || tabClockStarted_; }
    void Hide();
    void Destroy();

    HWND hwnd() const { return window_; }
    const RECT& safeRect() const { return safeRect_; }
    const RECT& triggerRect() const { return triggerRect_; }
    bool hasLayout() const { return hasLayout_; }

private:
    static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wParam,
                                       LPARAM lParam);
    static LRESULT CALLBACK OutlineWindowProc(HWND window, UINT message, WPARAM wParam,
                                              LPARAM lParam);
    LRESULT HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam);

    bool EnsureWindow();
    bool EnsureTooltip();
    bool HasLiveWindow() const noexcept;
    void SetVisibleTarget(bool visible);
    void SetTabTarget(bool extended);
    void ApplyClickThrough();
    void ApplyFrameAndAlpha();
    LONG CurrentTabWidth() const noexcept;
    void PaintTab(HDC dc, const RECT& bounds) const;
    void UpdateOutline(bool wanted);
    void HideOutline() noexcept;
    void PaintOutline(HWND window, HDC dc) const;
    void ClearLayout() noexcept;
    void ClearPointerState(HWND window, bool releaseCapture) noexcept;
    void UpdateTooltip();
    static double NowSeconds() noexcept;

    HINSTANCE instance_ = nullptr;
    HWND owner_ = nullptr;
    HWND window_ = nullptr;
    HWND tooltip_ = nullptr;
    DWORD threadId_ = 0;
    DWORD ownerThreadId_ = 0;
    DWORD ownerProcessId_ = 0;
    bool initialized_ = false;
    bool windowDestroying_ = false;
    ToggleHandler onToggle_;

    RECT buttonRect_{};
    RECT safeRect_{};
    RECT triggerRect_{};
    RECT expandedRect_{};
    RECT workArea_{};
    RECT appliedFrame_{};
    BYTE appliedAlpha_ = 0;
    bool hasLayout_ = false;
    bool hasAppliedFrame_ = false;
    bool hasAppliedAlpha_ = false;
    bool rightEdge_ = true;
    bool desiredVisible_ = false;
    bool presented_ = false;
    bool pinned_ = false;
    // Pointer-driven extension; the drawn tab extends for this or pinned_.
    bool extended_ = false;
    // Only the peek strip shows: clicks pass through so the strip never
    // covers the window's resize border (macOS ignoresMouseEvents).
    bool clickThrough_ = false;
    bool hovered_ = false;
    bool trackingMouse_ = false;
    bool pressed_ = false;
    UINT dpi_ = USER_DEFAULT_SCREEN_DPI;
    COLORREF accentColor_ = RGB(10, 132, 255);

    double visualProgress_ = 0.0;
    double visualStart_ = 0.0;
    double visualTarget_ = 0.0;
    double visualStartedAt_ = 0.0;
    bool visualClockStarted_ = false;
    // 0 = peek strip, 1 = fully extended tab.
    double tabProgress_ = 0.0;
    double tabStart_ = 0.0;
    double tabTarget_ = 0.0;
    double tabStartedAt_ = 0.0;
    bool tabClockStarted_ = false;
    LONG paintedTabWidth_ = -1;
    std::wstring tooltipText_;

    HWND outline_ = nullptr;
    bool outlineWanted_ = false;
    RECT outlineFrame_{};
    COLORREF outlineColor_ = RGB(10, 132, 255);
    UINT outlineDpi_ = USER_DEFAULT_SCREEN_DPI;
};

} // namespace ledge::native

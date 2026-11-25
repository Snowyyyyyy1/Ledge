#pragma once

#include <windows.h>

namespace ledge::native {

// A non-interactive edge preview shown while an eligible window is being
// moved. It is separate from EdgeIndicator: the indicator is a persistent
// control surface, while this preview is only a transient visual hint and
// must never take focus or steal the drag.
class SnapPreview final {
public:
    ~SnapPreview();

    bool Create(HINSTANCE instance, HWND owner);
    bool Show(const RECT& windowFrame, const RECT& workArea, bool rightEdge,
              UINT dpi, COLORREF accent);
    void Hide();
    void Tick();
    bool NeedsFastTick() const noexcept {
        return phase_ == Phase::entering || phase_ == Phase::exiting ||
               (phase_ == Phase::following && animationStartedAt_ > 0.0);
    }
    void Destroy();

    HWND hwnd() const noexcept { return window_; }

private:
    enum class Phase { hidden, entering, following, exiting };

    static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wParam,
                                       LPARAM lParam);
    LRESULT HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam);

    bool EnsureWindow();
    bool HasLiveWindow() const noexcept;
    void ResetVisualState() noexcept;
    bool ApplyFrame(const RECT& frame, BYTE opacity, bool show);
    static RECT BuildFrame(const RECT& windowFrame, const RECT& workArea,
                           bool rightEdge, UINT dpi) noexcept;
    static RECT OffsetOutside(const RECT& frame, const RECT& workArea,
                              bool rightEdge, UINT dpi) noexcept;
    static double NowSeconds() noexcept;

    HINSTANCE instance_ = nullptr;
    HWND window_ = nullptr;
    HWND owner_ = nullptr;
    DWORD threadId_ = 0;
    DWORD ownerThreadId_ = 0;
    DWORD ownerProcessId_ = 0;
    bool initialized_ = false;
    bool windowDestroying_ = false;

    RECT targetFrame_{};
    RECT currentFrame_{};
    RECT animationStartFrame_{};
    RECT workArea_{};
    bool rightEdge_ = false;
    UINT dpi_ = USER_DEFAULT_SCREEN_DPI;
    COLORREF accent_ = RGB(10, 132, 255);

    BYTE animationStartOpacity_ = 0;
    BYTE animationTargetOpacity_ = 242;
    BYTE currentOpacity_ = 0;
    // What the HWND currently shows, so per-sample calls can skip no-ops.
    RECT appliedFrame_{};
    BYTE appliedOpacity_ = 0;
    double animationStartedAt_ = 0.0;
    Phase phase_ = Phase::hidden;
};

} // namespace ledge::native

#pragma once

#include <windows.h>

#include <string>
#include <vector>

namespace ledge::native {

// Left-click tray surface, the Windows counterpart of the macOS status-item
// popover (StatusPopover.swift). Right-click and keyboard invocation keep the
// native context menu, so this is an additive presentation of the same
// commands: every item carries the tray menu's own command id and App
// dispatches the result exactly as it dispatches a TrackPopupMenu return.
struct TrayFlyoutRow {
    std::wstring title;
    HICON icon = nullptr;        // borrowed; the caller owns and destroys it
    std::wstring toggleLabel;
    UINT toggleCommand = 0;
    HMENU moreMenu = nullptr;    // borrowed per-window submenu (pin / put back)
    bool expanded = false;
};

struct TrayFlyoutAction {
    std::wstring label;
    UINT command = 0;
    bool enabled = true;
    bool separatorBefore = false;
    HMENU submenu = nullptr;     // borrowed; when set the row opens it instead of returning command
};

struct TrayFlyoutModel {
    std::wstring headline;
    std::wstring detail;         // status notices; empty hides the line
    std::wstring emptyTitle;     // shown when rows is empty
    std::wstring emptyHint;
    std::vector<TrayFlyoutRow> rows;
    std::vector<TrayFlyoutAction> actions;
};

// Pure layout + GDI painting, separated from the window so the render test can
// draw it into a memory DC without an interactive session.
class TrayFlyoutView final {
public:
    enum class Part { none, rowToggle, rowMore, action };
    struct Hot {
        RECT rect{};
        Part part = Part::none;
        std::size_t index = 0;
        bool enabled = true;
    };

    void Layout(const TrayFlyoutModel& model, UINT dpi, HDC measureDc);
    void Paint(HDC dc, bool dark, int hotIndex, bool pressed) const;
    int HitTest(POINT client) const noexcept;
    SIZE size() const noexcept { return size_; }
    const std::vector<Hot>& hots() const noexcept { return hots_; }
    UINT dpi() const noexcept { return dpi_; }

private:
    struct Fonts {
        HFONT body = nullptr;
        HFONT strong = nullptr;
    };
    Fonts CreateFonts() const;
    static void DestroyFonts(Fonts& fonts) noexcept;
    LONG Scale(LONG logical) const noexcept;

    const TrayFlyoutModel* model_ = nullptr;
    UINT dpi_ = USER_DEFAULT_SCREEN_DPI;
    LONG buttonHeight_ = 0;
    SIZE size_{};
    RECT header_{};
    RECT empty_{};
    std::vector<RECT> rowRects_;
    std::vector<RECT> separators_;
    std::vector<Hot> hots_;
};

class TrayFlyout final {
public:
    struct Result {
        UINT command = 0;
        // True when focus moving elsewhere closed the flyout. App uses it to
        // swallow the tray click that caused the deactivation, so clicking the
        // icon again closes the flyout instead of reopening it.
        bool dismissedByDeactivation = false;
        // The shell did not let the flyout take the foreground, so it could
        // neither receive keys nor close on an outside click. App falls back to
        // the context menu, which Windows dismisses on its own.
        bool failedToActivate = false;
    };

    // Modal like TrackPopupMenu: runs a nested message loop and returns the
    // chosen command (0 when cancelled). A WM_QUIT seen by the loop is reposted.
    static Result Run(HINSTANCE instance, HWND owner, const TrayFlyoutModel& model,
                      POINT anchor);

private:
    static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wParam,
                                       LPARAM lParam);
    LRESULT HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam);
    void Activate(int hotIndex);
    void TrackSubmenu(HMENU menu, const RECT& anchor);
    void SetHot(int hotIndex);
    int NextEnabled(int from, int step) const noexcept;

    HWND window_ = nullptr;
    const TrayFlyoutModel* model_ = nullptr;
    TrayFlyoutView view_;
    bool dark_ = false;
    int hot_ = -1;
    bool pressed_ = false;
    bool trackingMouse_ = false;
    bool suppressDeactivate_ = false;
    bool done_ = false;
    Result result_;
};

// Win32 popup menus stay light under the Windows dark theme unless the
// process opts in. Call before every TrackPopupMenu so the menu matches the
// flyout and edge indicator, including after the user switches themes.
// A no-op before Windows 10 1903, where the menu keeps the light theme.
void MatchMenusToAppTheme() noexcept;

} // namespace ledge::native

#include "TrayFlyout.h"

#include <dwmapi.h>
#include <shellscalingapi.h>

#include <algorithm>

namespace ledge::native {
namespace {
constexpr wchar_t kClassName[] = L"LedgeTrayFlyout";

// Logical (96 DPI) metrics. Win11 flyouts use 4 px control corners, 12 px
// content insets and sit 12 px off the taskbar; the row height leaves room
// for a 20 px app icon, matching the macOS popover's rhythm. Heights are
// floors: Layout grows them with the system text size.
constexpr LONG kWidth = 340;
constexpr LONG kInset = 12;
constexpr LONG kHoverInset = 4;
constexpr LONG kCorner = 4;
constexpr LONG kRowHeight = 40;
constexpr LONG kActionHeight = 32;
constexpr LONG kIcon = 20;
constexpr LONG kButtonHeight = 26;
constexpr LONG kButtonPadding = 10;
constexpr LONG kGap = 8;
constexpr LONG kSeparatorHeight = 9;
constexpr LONG kTaskbarGap = 12;

// Win11 Fluent neutral surfaces. Hover and pressed fills are mixed from the
// text colour so they track the theme instead of adding more constants.
struct Palette {
    COLORREF background;
    COLORREF text;
    COLORREF secondary;
    COLORREF disabled;
    COLORREF separator;
};
constexpr Palette kLight{RGB(249, 249, 249), RGB(27, 27, 27), RGB(96, 96, 96),
                         RGB(160, 160, 160), RGB(229, 229, 229)};
constexpr Palette kDark{RGB(44, 44, 44), RGB(255, 255, 255), RGB(206, 206, 206),
                        RGB(120, 120, 120), RGB(64, 64, 64)};

COLORREF MixColor(COLORREF first, COLORREF second, int firstWeightPercent) noexcept {
    const int weight = std::clamp(firstWeightPercent, 0, 100);
    const int inverse = 100 - weight;
    return RGB((GetRValue(first) * weight + GetRValue(second) * inverse) / 100,
               (GetGValue(first) * weight + GetGValue(second) * inverse) / 100,
               (GetBValue(first) * weight + GetBValue(second) * inverse) / 100);
}

void FillRounded(HDC dc, const RECT& bounds, COLORREF fill, int radius) {
    HBRUSH brush = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, 1, fill);
    if (brush == nullptr || pen == nullptr) {
        if (brush != nullptr) DeleteObject(brush);
        if (pen != nullptr) DeleteObject(pen);
        return;
    }
    const HGDIOBJ oldBrush = SelectObject(dc, brush);
    const HGDIOBJ oldPen = SelectObject(dc, pen);
    RoundRect(dc, bounds.left, bounds.top, bounds.right, bounds.bottom, radius, radius);
    SelectObject(dc, oldBrush);
    SelectObject(dc, oldPen);
    DeleteObject(brush);
    DeleteObject(pen);
}

void FillSolid(HDC dc, const RECT& bounds, COLORREF fill) {
    HBRUSH brush = CreateSolidBrush(fill);
    if (brush == nullptr) return;
    FillRect(dc, &bounds, brush);
    DeleteObject(brush);
}

void DrawLabel(HDC dc, HFONT font, const std::wstring& text, RECT bounds, COLORREF color,
               UINT format) {
    const HGDIOBJ oldFont = SelectObject(dc, font);
    SetTextColor(dc, color);
    DrawTextW(dc, text.c_str(), static_cast<int>(text.size()), &bounds,
              format | DT_NOPREFIX);
    SelectObject(dc, oldFont);
}

SIZE MeasureLine(HDC dc, HFONT font, const std::wstring& text) {
    SIZE extent{};
    const HGDIOBJ oldFont = SelectObject(dc, font);
    GetTextExtentPoint32W(dc, text.c_str(), static_cast<int>(text.size()), &extent);
    SelectObject(dc, oldFont);
    return extent;
}

LONG MeasureWrapped(HDC dc, HFONT font, const std::wstring& text, LONG width) {
    if (text.empty()) return 0;
    RECT bounds{0, 0, width, 0};
    const HGDIOBJ oldFont = SelectObject(dc, font);
    DrawTextW(dc, text.c_str(), static_cast<int>(text.size()), &bounds,
              DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    SelectObject(dc, oldFont);
    return bounds.bottom - bounds.top;
}

LONG LineHeight(HDC dc, HFONT font) {
    TEXTMETRICW metrics{};
    const HGDIOBJ oldFont = SelectObject(dc, font);
    GetTextMetricsW(dc, &metrics);
    SelectObject(dc, oldFont);
    return metrics.tmHeight;
}

// Same source as EdgeIndicator: the classic system colours do not follow the
// Windows dark theme, the per-user app theme switch does.
bool SystemUsesDarkAppearance() noexcept {
    DWORD value = 1;
    DWORD size = sizeof(value);
    if (RegGetValueW(HKEY_CURRENT_USER,
                     L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size) != ERROR_SUCCESS) {
        return false;
    }
    return value == 0;
}

DWORD WindowsBuild() noexcept {
    using RtlGetVersionProc = LONG(WINAPI*)(OSVERSIONINFOW*);
    const auto rtlGetVersion = reinterpret_cast<RtlGetVersionProc>(
        GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlGetVersion"));
    OSVERSIONINFOW version{sizeof(version)};
    return rtlGetVersion && rtlGetVersion(&version) == 0 ? version.dwBuildNumber : 0;
}
} // namespace

void MatchMenusToAppTheme() noexcept {
    // uxtheme's unnamed exports: 135 SetPreferredAppMode, 136 FlushMenuThemes.
    // Before 1903 (build 18362) ordinal 135 has a different signature.
    using SetPreferredAppModeProc = int(WINAPI*)(int);
    using FlushMenuThemesProc = void(WINAPI*)();
    struct Exports {
        SetPreferredAppModeProc setPreferredAppMode = nullptr;
        FlushMenuThemesProc flushMenuThemes = nullptr;
    };
    static const Exports exports = [] {
        Exports found;
        if (WindowsBuild() < 18362) return found;
        HMODULE uxtheme = LoadLibraryExW(L"uxtheme.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!uxtheme) return found;
        found.setPreferredAppMode = reinterpret_cast<SetPreferredAppModeProc>(
            GetProcAddress(uxtheme, MAKEINTRESOURCEA(135)));
        found.flushMenuThemes = reinterpret_cast<FlushMenuThemesProc>(
            GetProcAddress(uxtheme, MAKEINTRESOURCEA(136)));
        return found;
    }();
    if (!exports.setPreferredAppMode || !exports.flushMenuThemes) return;
    constexpr int kForceDark = 2;
    constexpr int kForceLight = 3;
    exports.setPreferredAppMode(SystemUsesDarkAppearance() ? kForceDark : kForceLight);
    exports.flushMenuThemes();
}

LONG TrayFlyoutView::Scale(LONG logical) const noexcept {
    return MulDiv(logical, static_cast<int>(dpi_), USER_DEFAULT_SCREEN_DPI);
}

TrayFlyoutView::Fonts TrayFlyoutView::CreateFonts() const {
    // The system message font at this monitor's DPI, so the flyout follows
    // the user's text scaling like the native menu next to it.
    NONCLIENTMETRICSW metrics{sizeof(metrics)};
    Fonts fonts;
    if (!SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0, dpi_)) {
        return fonts;
    }
    fonts.body = CreateFontIndirectW(&metrics.lfMessageFont);
    LOGFONTW strong = metrics.lfMessageFont;
    strong.lfWeight = FW_SEMIBOLD;
    fonts.strong = CreateFontIndirectW(&strong);
    return fonts;
}

void TrayFlyoutView::DestroyFonts(Fonts& fonts) noexcept {
    if (fonts.body != nullptr) DeleteObject(fonts.body);
    if (fonts.strong != nullptr) DeleteObject(fonts.strong);
    fonts = {};
}

void TrayFlyoutView::Layout(const TrayFlyoutModel& model, UINT dpi, HDC measureDc) {
    model_ = &model;
    dpi_ = dpi == 0 ? USER_DEFAULT_SCREEN_DPI : dpi;
    rowRects_.clear();
    separators_.clear();
    hots_.clear();
    Fonts fonts = CreateFonts();
    const HFONT body = fonts.body ? fonts.body : static_cast<HFONT>(GetStockObject(DEFAULT_GUI_FONT));
    const HFONT strong = fonts.strong ? fonts.strong : body;

    const LONG width = Scale(kWidth);
    const LONG inset = Scale(kInset);
    const LONG textWidth = width - inset * 2;
    LONG y = Scale(kGap);

    const LONG strongLine = LineHeight(measureDc, strong);
    const LONG bodyLine = LineHeight(measureDc, body);
    const LONG rowHeight = std::max(Scale(kRowHeight), std::max(bodyLine, Scale(kIcon)) + Scale(kGap) * 2);
    const LONG actionHeight = std::max(Scale(kActionHeight), bodyLine + Scale(kGap) * 2);
    buttonHeight_ = std::max(Scale(kButtonHeight), bodyLine + Scale(kGap));
    LONG headerHeight = strongLine;
    if (!model.detail.empty()) headerHeight += MeasureWrapped(measureDc, body, model.detail, textWidth);
    header_ = {inset, y, width - inset, y + headerHeight};
    y = header_.bottom + Scale(kGap);

    const auto addSeparator = [&]() {
        separators_.push_back({Scale(kHoverInset), y + Scale(kSeparatorHeight) / 2,
                               width - Scale(kHoverInset), y + Scale(kSeparatorHeight) / 2 + 1});
        y += Scale(kSeparatorHeight);
    };
    addSeparator();

    if (model.rows.empty()) {
        const LONG hint = MeasureWrapped(measureDc, body, model.emptyHint, textWidth);
        empty_ = {inset, y + Scale(kGap), width - inset, y + Scale(kGap) + bodyLine + hint};
        y = empty_.bottom + Scale(kGap);
    } else {
        empty_ = {};
        const LONG buttonHeight = buttonHeight_;
        for (std::size_t index = 0; index < model.rows.size(); ++index) {
            const auto& row = model.rows[index];
            RECT rowRect{Scale(kHoverInset), y, width - Scale(kHoverInset), y + rowHeight};
            rowRects_.push_back(rowRect);
            const LONG middle = (rowRect.top + rowRect.bottom) / 2;
            RECT more{width - inset - buttonHeight, middle - buttonHeight / 2,
                      width - inset, middle + buttonHeight / 2};
            // Toggle first so keyboard order reads row → its "more" button;
            // HitTest walks backwards so the button wins inside the row.
            hots_.push_back({rowRect, Part::rowToggle, index, row.toggleCommand != 0});
            hots_.push_back({more, Part::rowMore, index, row.moreMenu != nullptr});
            y = rowRect.bottom;
        }
        y += Scale(kGap) / 2;
    }

    for (std::size_t index = 0; index < model.actions.size(); ++index) {
        const auto& action = model.actions[index];
        if (action.separatorBefore || index == 0) addSeparator();
        RECT rect{Scale(kHoverInset), y, width - Scale(kHoverInset), y + actionHeight};
        hots_.push_back({rect, Part::action, index,
                         action.enabled && (action.command != 0 || action.submenu != nullptr)});
        y = rect.bottom;
    }
    y += Scale(kHoverInset);
    size_ = {width, y};
    DestroyFonts(fonts);
}

int TrayFlyoutView::HitTest(POINT client) const noexcept {
    for (std::size_t index = hots_.size(); index-- > 0;) {
        if (PtInRect(&hots_[index].rect, client)) return static_cast<int>(index);
    }
    return -1;
}

void TrayFlyoutView::Paint(HDC dc, bool dark, int hotIndex, bool pressed) const {
    if (model_ == nullptr) return;
    const auto& model = *model_;
    const Palette& palette = dark ? kDark : kLight;
    Fonts fonts = CreateFonts();
    const HFONT body = fonts.body ? fonts.body : static_cast<HFONT>(GetStockObject(DEFAULT_GUI_FONT));
    const HFONT strong = fonts.strong ? fonts.strong : body;
    SetBkMode(dc, TRANSPARENT);

    const RECT all{0, 0, size_.cx, size_.cy};
    FillSolid(dc, all, palette.background);
    const COLORREF hoverFill = MixColor(palette.text, palette.background, pressed ? 9 : 6);
    const COLORREF controlFill = MixColor(palette.text, palette.background, 7);
    const int corner = Scale(kCorner) * 2;  // RoundRect takes the ellipse diameter
    const Hot* hot = hotIndex >= 0 && hotIndex < static_cast<int>(hots_.size())
        ? &hots_[static_cast<std::size_t>(hotIndex)] : nullptr;

    // Header: state headline plus any notices (shortcuts unavailable, rollback, …).
    const LONG strongLine = LineHeight(dc, strong);
    DrawLabel(dc, strong, model.headline,
              {header_.left, header_.top, header_.right, header_.top + strongLine},
              palette.text, DT_SINGLELINE | DT_END_ELLIPSIS);
    if (!model.detail.empty()) {
        DrawLabel(dc, body, model.detail,
                  {header_.left, header_.top + strongLine, header_.right, header_.bottom},
                  palette.secondary, DT_WORDBREAK);
    }

    for (const auto& line : separators_) FillSolid(dc, line, palette.separator);

    if (model.rows.empty()) {
        const LONG bodyLine = LineHeight(dc, body);
        DrawLabel(dc, strong, model.emptyTitle,
                  {empty_.left, empty_.top, empty_.right, empty_.top + bodyLine},
                  palette.text, DT_SINGLELINE | DT_END_ELLIPSIS);
        DrawLabel(dc, body, model.emptyHint,
                  {empty_.left, empty_.top + bodyLine, empty_.right, empty_.bottom},
                  palette.secondary, DT_WORDBREAK);
    }

    for (std::size_t index = 0; index < model.rows.size() && index < rowRects_.size(); ++index) {
        const auto& row = model.rows[index];
        const RECT& rowRect = rowRects_[index];
        const RECT& moreRect = hots_[index * 2 + 1].rect;
        const bool rowHot = hot != nullptr && hot->part != Part::action && hot->index == index;
        if (rowHot) FillRounded(dc, rowRect, hoverFill, corner);

        const LONG inset = Scale(kInset) - Scale(kHoverInset);
        const LONG icon = Scale(kIcon);
        const LONG middle = (rowRect.top + rowRect.bottom) / 2;
        const LONG iconLeft = rowRect.left + inset;
        if (row.icon != nullptr) {
            DrawIconEx(dc, iconLeft, middle - icon / 2, row.icon, icon, icon, 0, nullptr, DI_NORMAL);
        } else {
            FillRounded(dc, {iconLeft, middle - icon / 2, iconLeft + icon, middle + icon / 2},
                        MixColor(palette.text, palette.background, 14), corner);
        }

        // Primary action as a pill, like the macOS row button; the label is the
        // tray menu's own toggle wording for this window's state.
        const SIZE label = MeasureLine(dc, body, row.toggleLabel);
        const LONG buttonHeight = buttonHeight_;
        RECT button{moreRect.left - Scale(kGap) / 2 - label.cx - Scale(kButtonPadding) * 2,
                    middle - buttonHeight / 2, moreRect.left - Scale(kGap) / 2,
                    middle + buttonHeight / 2};
        FillRounded(dc, button, rowHot && hot->part == Part::rowToggle && pressed
                                    ? MixColor(palette.text, palette.background, 12)
                                    : controlFill, corner);
        DrawLabel(dc, body, row.toggleLabel, button, palette.text,
                  DT_SINGLELINE | DT_CENTER | DT_VCENTER);

        if (rowHot && hot->part == Part::rowMore) {
            FillRounded(dc, moreRect, MixColor(palette.text, palette.background, pressed ? 14 : 10), corner);
        }
        const LONG dot = std::max(2L, Scale(3));
        const LONG spacing = Scale(5);
        const LONG cx = (moreRect.left + moreRect.right) / 2;
        const LONG cy = (moreRect.top + moreRect.bottom) / 2;
        for (int offset = -1; offset <= 1; ++offset) {
            const LONG x = cx + offset * spacing;
            FillRounded(dc, {x - dot / 2, cy - dot / 2, x - dot / 2 + dot, cy - dot / 2 + dot},
                        row.moreMenu ? palette.secondary : palette.disabled, dot);
        }

        RECT title{iconLeft + icon + Scale(kGap) + Scale(kHoverInset), rowRect.top,
                   button.left - Scale(kGap), rowRect.bottom};
        DrawLabel(dc, row.expanded ? strong : body, row.title, title, palette.text,
                  DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS);
    }

    for (std::size_t index = 0; index < hots_.size(); ++index) {
        const auto& item = hots_[index];
        if (item.part != Part::action) continue;
        const auto& action = model.actions[item.index];
        if (static_cast<int>(index) == hotIndex && item.enabled) {
            FillRounded(dc, item.rect, hoverFill, corner);
        }
        RECT text = item.rect;
        text.left += Scale(kInset) - Scale(kHoverInset);
        text.right -= Scale(kInset) - Scale(kHoverInset);
        DrawLabel(dc, body, action.label, text, item.enabled ? palette.text : palette.disabled,
                  DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS);
    }
    DestroyFonts(fonts);
}

TrayFlyout::Result TrayFlyout::Run(HINSTANCE instance, HWND owner, const TrayFlyoutModel& model,
                                   POINT anchor) {
    TrayFlyout flyout;
    flyout.model_ = &model;
    flyout.dark_ = SystemUsesDarkAppearance();

    const HMONITOR monitor = MonitorFromPoint(anchor, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{sizeof(info)};
    UINT dpiX = USER_DEFAULT_SCREEN_DPI, dpiY = USER_DEFAULT_SCREEN_DPI;
    if (!GetMonitorInfoW(monitor, &info) ||
        FAILED(GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &dpiX, &dpiY)) || dpiX == 0) {
        dpiX = USER_DEFAULT_SCREEN_DPI;
    }
    HDC screen = GetDC(nullptr);
    flyout.view_.Layout(model, dpiX, screen);
    ReleaseDC(nullptr, screen);

    // Sit beside the taskbar on whichever side the anchor (the tray icon) is,
    // centred on it and kept inside the work area.
    const SIZE size = flyout.view_.size();
    const RECT work = info.rcWork;
    const LONG gap = MulDiv(kTaskbarGap, static_cast<int>(dpiX), USER_DEFAULT_SCREEN_DPI);
    const auto clamp = [](LONG value, LONG low, LONG high) {
        return high < low ? low : std::clamp(value, low, high);
    };
    LONG x = clamp(anchor.x - size.cx / 2, work.left + gap, work.right - size.cx - gap);
    LONG y = clamp(anchor.y - size.cy / 2, work.top + gap, work.bottom - size.cy - gap);
    if (anchor.y >= work.bottom) y = work.bottom - size.cy - gap;
    else if (anchor.y < work.top) y = work.top + gap;
    else if (anchor.x >= work.right) x = work.right - size.cx - gap;
    else if (anchor.x < work.left) x = work.left + gap;

    WNDCLASSEXW klass{sizeof(WNDCLASSEXW)};
    klass.hInstance = instance;
    klass.lpfnWndProc = &TrayFlyout::WindowProc;
    klass.lpszClassName = kClassName;
    klass.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        flyout.result_.failedToActivate = true;
        return flyout.result_;
    }
    const HWND window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, kClassName,
                                        model.headline.c_str(), WS_POPUP, x, y, size.cx, size.cy,
                                        owner, nullptr, instance, &flyout);
    if (window == nullptr) {
        flyout.result_.failedToActivate = true;
        return flyout.result_;
    }
    // Rounded corners and the matching DWM border/shadow on Windows 11; older
    // builds ignore both attributes and keep a square popup.
    const DWM_WINDOW_CORNER_PREFERENCE corners = DWMWCP_ROUND;
    DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &corners, sizeof(corners));
    const BOOL dark = flyout.dark_ ? TRUE : FALSE;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));

    ShowWindow(window, SW_SHOWNORMAL);
    if (!SetForegroundWindow(window) || GetForegroundWindow() != window) {
        DestroyWindow(window);
        flyout.result_ = {};
        flyout.result_.failedToActivate = true;
        return flyout.result_;
    }
    SetFocus(window);

    MSG message{};
    while (!flyout.done_) {
        const BOOL received = GetMessageW(&message, nullptr, 0, 0);
        if (received == -1) break;
        if (received == 0) {
            PostQuitMessage(static_cast<int>(message.wParam));
            break;
        }
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    if (IsWindow(window)) DestroyWindow(window);
    return flyout.result_;
}

LRESULT CALLBACK TrayFlyout::WindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    auto* self = reinterpret_cast<TrayFlyout*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto* create = reinterpret_cast<CREATESTRUCTW*>(lParam);
        self = static_cast<TrayFlyout*>(create->lpCreateParams);
        self->window_ = window;
        SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    return self ? self->HandleMessage(window, message, wParam, lParam)
                : DefWindowProcW(window, message, wParam, lParam);
}

void TrayFlyout::SetHot(int hotIndex) {
    if (hotIndex == hot_) return;
    hot_ = hotIndex;
    if (window_ != nullptr) InvalidateRect(window_, nullptr, FALSE);
}

int TrayFlyout::NextEnabled(int from, int step) const noexcept {
    const auto& hots = view_.hots();
    const int count = static_cast<int>(hots.size());
    if (count == 0) return -1;
    int index = from;
    for (int attempt = 0; attempt < count; ++attempt) {
        index = (index + step + count) % count;
        if (hots[static_cast<std::size_t>(index)].enabled) return index;
    }
    return -1;
}

void TrayFlyout::Activate(int hotIndex) {
    const auto& hots = view_.hots();
    if (hotIndex < 0 || hotIndex >= static_cast<int>(hots.size())) return;
    const auto& item = hots[static_cast<std::size_t>(hotIndex)];
    if (!item.enabled || model_ == nullptr) return;
    switch (item.part) {
        case TrayFlyoutView::Part::rowToggle:
            result_.command = model_->rows[item.index].toggleCommand;
            done_ = true;
            return;
        case TrayFlyoutView::Part::action: {
            const auto& action = model_->actions[item.index];
            if (action.submenu != nullptr) {
                TrackSubmenu(action.submenu, item.rect);
                return;
            }
            result_.command = action.command;
            done_ = true;
            return;
        }
        case TrayFlyoutView::Part::rowMore:
            TrackSubmenu(model_->rows[item.index].moreMenu, item.rect);
            return;
        case TrayFlyoutView::Part::none:
            return;
    }
}

void TrayFlyout::TrackSubmenu(HMENU menu, const RECT& anchor) {
    POINT origin{anchor.left, anchor.bottom};
    ClientToScreen(window_, &origin);
    // The menu is owned by the flyout; keep the flyout open while it
    // tracks, then close if the click that ended it landed elsewhere.
    suppressDeactivate_ = true;
    MatchMenusToAppTheme();
    const UINT command = TrackPopupMenu(menu,
                                        TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_LEFTALIGN | TPM_TOPALIGN,
                                        origin.x, origin.y, 0, window_, nullptr);
    suppressDeactivate_ = false;
    if (command != 0) {
        result_.command = command;
        done_ = true;
    } else if (GetForegroundWindow() != window_) {
        result_.dismissedByDeactivation = true;
        done_ = true;
    }
}

LRESULT TrayFlyout::HandleMessage(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
    switch (message) {
        case WM_ACTIVATE:
            if (LOWORD(wParam) == WA_INACTIVE && !suppressDeactivate_ && !done_) {
                result_.dismissedByDeactivation = true;
                done_ = true;
            }
            return 0;
        case WM_MOUSEMOVE: {
            if (!trackingMouse_) {
                TRACKMOUSEEVENT tracking{sizeof(tracking), TME_LEAVE, window, 0};
                trackingMouse_ = TrackMouseEvent(&tracking) != FALSE;
            }
            const POINT point{static_cast<LONG>(static_cast<SHORT>(LOWORD(lParam))),
                              static_cast<LONG>(static_cast<SHORT>(HIWORD(lParam)))};
            SetHot(view_.HitTest(point));
            return 0;
        }
        case WM_MOUSELEAVE:
            trackingMouse_ = false;
            pressed_ = false;
            SetHot(-1);
            return 0;
        case WM_LBUTTONDOWN: {
            const POINT point{static_cast<LONG>(static_cast<SHORT>(LOWORD(lParam))),
                              static_cast<LONG>(static_cast<SHORT>(HIWORD(lParam)))};
            pressed_ = true;
            hot_ = -2;  // force a repaint even when the hot item is unchanged
            SetHot(view_.HitTest(point));
            return 0;
        }
        case WM_LBUTTONUP: {
            const POINT point{static_cast<LONG>(static_cast<SHORT>(LOWORD(lParam))),
                              static_cast<LONG>(static_cast<SHORT>(HIWORD(lParam)))};
            const bool wasPressed = pressed_;
            pressed_ = false;
            const int hit = view_.HitTest(point);
            InvalidateRect(window, nullptr, FALSE);
            if (wasPressed && hit >= 0 && hit == hot_) Activate(hit);
            return 0;
        }
        case WM_KEYDOWN:
            switch (wParam) {
                case VK_ESCAPE:
                    done_ = true;
                    return 0;
                case VK_DOWN:
                case VK_TAB:
                    SetHot(NextEnabled(hot_ < 0 ? -1 : hot_,
                                       wParam == VK_TAB && (GetKeyState(VK_SHIFT) & 0x8000) ? -1 : 1));
                    return 0;
                case VK_UP:
                    SetHot(NextEnabled(hot_ < 0 ? 0 : hot_, -1));
                    return 0;
                case VK_RETURN:
                case VK_SPACE:
                    Activate(hot_);
                    return 0;
                default:
                    return 0;
            }
        case WM_PAINT: {
            PAINTSTRUCT paint{};
            HDC dc = BeginPaint(window, &paint);
            RECT client{};
            GetClientRect(window, &client);
            // Double-buffer: hover repaints the whole surface.
            HDC memory = CreateCompatibleDC(dc);
            HBITMAP bitmap = CreateCompatibleBitmap(dc, client.right, client.bottom);
            if (memory != nullptr && bitmap != nullptr) {
                const HGDIOBJ old = SelectObject(memory, bitmap);
                view_.Paint(memory, dark_, hot_, pressed_);
                BitBlt(dc, 0, 0, client.right, client.bottom, memory, 0, 0, SRCCOPY);
                SelectObject(memory, old);
            } else {
                view_.Paint(dc, dark_, hot_, pressed_);
            }
            if (bitmap != nullptr) DeleteObject(bitmap);
            if (memory != nullptr) DeleteDC(memory);
            EndPaint(window, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_NCDESTROY:
            SetWindowLongPtrW(window, GWLP_USERDATA, 0);
            window_ = nullptr;
            done_ = true;
            return DefWindowProcW(window, message, wParam, lParam);
        default:
            return DefWindowProcW(window, message, wParam, lParam);
    }
}

} // namespace ledge::native

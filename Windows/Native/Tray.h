#pragma once

#include <windows.h>
#include <shellapi.h>

#include <string>

namespace ledge::native {

class Tray final {
public:
    static constexpr UINT kIconId = 1;

    bool Create(HWND owner, HINSTANCE instance);
    bool Readd();
    void SetTooltip(const std::wstring& text) noexcept;
    bool SuppressTooltip() noexcept;
    void RestoreTooltip() noexcept;
    void SetFocus();
    void Destroy();
    bool UsesVersion4Callbacks() const noexcept { return version4Callbacks_; }
    bool GetRect(RECT& rect) const noexcept;

private:
    HWND owner_ = nullptr;
    NOTIFYICONDATAW icon_{};
    HICON iconHandle_ = nullptr;
    bool ownsIcon_ = false;
    bool registered_ = false;
    bool version4Callbacks_ = false;
    bool tooltipSuppressed_ = false;
    bool guidPreferred_ = true;
};

}

#include "Tray.h"

#include "Log.h"
#include "ResourceIds.h"

#include <shellapi.h>

#include <algorithm>

namespace ledge::native {
namespace {
constexpr UINT kTrayMessage = WM_APP + 10;
constexpr GUID kTrayGuid{
    0x7f1b0d44,
    0x1b45,
    0x4af7,
    {0x9e, 0x6a, 0x2c, 0x1f, 0x6a, 0x8b, 0x9a, 0x17}};

HICON CreateProductIcon(HINSTANCE instance) {
    // The product mark is compiled into this executable
    // (LEDGE_ICON_RESOURCE_ID, version.rc.in) so the tray shows the same icon as
    // Explorer and the taskbar. Ask for the notification-area size; a shell
    // that reports zero metrics still gets a sensible default from LoadImage.
    const int width = GetSystemMetrics(SM_CXSMICON);
    const int height = GetSystemMetrics(SM_CYSMICON);
    HICON icon = static_cast<HICON>(LoadImageW(instance,
                                               MAKEINTRESOURCEW(LEDGE_ICON_RESOURCE_ID),
                                               IMAGE_ICON,
                                               width > 0 ? width : 0,
                                               height > 0 ? height : 0,
                                               LR_DEFAULTCOLOR));
    if (!icon) {
        Log(L"Could not load the product icon resource %d: %lu",
            static_cast<int>(LEDGE_ICON_RESOURCE_ID), GetLastError());
    }
    return icon;
}
}

bool Tray::Create(HWND owner, HINSTANCE instance) {
    if (!owner || !IsWindow(owner)) {
        Log(L"Cannot create tray icon without a valid owner window");
        return false;
    }
    // Keep Create idempotent for recovery paths. A failed/repeated
    // initialization must not leave the previous HICON registered or leak a
    // privately-created icon before replacing the owner and identity.
    if (registered_ || iconHandle_) Destroy();
    owner_ = owner;
    guidPreferred_ = true;
    icon_.cbSize = sizeof(icon_);
    icon_.hWnd = owner_;
    icon_.uID = kIconId;
    // NIS_HIDDEN is a modification state, not an add-time presentation flag.
    // Passing NIF_STATE with that state caused some Explorer/remote shells to
    // register the icon successfully while keeping it invisible.
    icon_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_GUID | NIF_SHOWTIP;
    icon_.uCallbackMessage = kTrayMessage;
    iconHandle_ = CreateProductIcon(instance);
    ownsIcon_ = iconHandle_ != nullptr;
    if (!iconHandle_) iconHandle_ = LoadIconW(nullptr, IDI_APPLICATION);
    icon_.hIcon = iconHandle_;
    if (!icon_.hIcon) {
        Log(L"Could not create a tray icon: %lu", GetLastError());
        return false;
    }
    icon_.guidItem = kTrayGuid;
    icon_.uVersion = NOTIFYICON_VERSION_4;
    icon_.dwState = 0;
    icon_.dwStateMask = 0;
    wcscpy_s(icon_.szTip, L"Ledge Windows");

    return Readd();
}

bool Tray::Readd() {
    if (!icon_.hWnd || !IsWindow(icon_.hWnd) || !icon_.hIcon) return false;
    version4Callbacks_ = false;
    tooltipSuppressed_ = false;
    if (registered_) {
        SetLastError(ERROR_SUCCESS);
        if (!Shell_NotifyIconW(NIM_DELETE, &icon_)) {
            Log(L"Shell_NotifyIconW(NIM_DELETE before re-add) failed: %lu",
                GetLastError());
        }
        registered_ = false;
    }

    // Keep the GUID as the preferred identity across Explorer restarts, but
    // retain the owner/id fallback for shells that reject NIF_GUID. The
    // current icon_ always describes the identity of the last successful
    // registration, which keeps delete/modify/GetRect paired correctly.
    NOTIFYICONDATAW add = icon_;
    if (guidPreferred_) add.uFlags |= NIF_GUID;
    else add.uFlags &= ~NIF_GUID;
    SetLastError(ERROR_SUCCESS);
    if (!Shell_NotifyIconW(NIM_ADD, &add)) {
        const DWORD addError = GetLastError();
        Log(L"Shell_NotifyIconW(NIM_ADD, guid-backed) failed: %lu", addError);
        // Some older shells and remote-session shells reject NIF_GUID even
        // though they support ordinary notification icons. Fall back to the
        // owner/id identity so the app remains usable instead of exiting with
        // no tray affordance.
        if (!guidPreferred_) return false;
        NOTIFYICONDATAW fallback = icon_;
        fallback.uFlags &= ~NIF_GUID;
        SetLastError(ERROR_SUCCESS);
        if (!Shell_NotifyIconW(NIM_ADD, &fallback)) {
            Log(L"Shell_NotifyIconW(NIM_ADD, owner/id fallback) failed: %lu",
                GetLastError());
            return false;
        }
        icon_ = fallback;
        guidPreferred_ = false;
        Log(L"Shell accepted legacy owner/id tray identity after GUID failure");
    } else {
        icon_ = add;
    }
    registered_ = true;
    Log(L"Shell accepted Ledge tray icon");
    SetLastError(ERROR_SUCCESS);
    if (!Shell_NotifyIconW(NIM_SETVERSION, &icon_)) {
        Log(L"Shell_NotifyIconW(NIM_SETVERSION) failed; using legacy callback layout: %lu",
            GetLastError());
    } else {
        version4Callbacks_ = true;
    }
    NOTIFYICONIDENTIFIER identifier{};
    identifier.cbSize = sizeof(identifier);
    identifier.hWnd = icon_.hWnd;
    identifier.uID = icon_.uID;
    if ((icon_.uFlags & NIF_GUID) != 0) identifier.guidItem = icon_.guidItem;
    RECT location{};
    const HRESULT placement = Shell_NotifyIconGetRect(&identifier, &location);
    if (placement == S_OK) {
        Log(L"Tray icon registered at (%ld,%ld)-(%ld,%ld)", location.left, location.top,
            location.right, location.bottom);
    } else {
        Log(L"Tray icon registered; Shell_NotifyIconGetRect unavailable: 0x%08lX",
            static_cast<unsigned long>(placement));
    }
    return true;
}

void Tray::SetTooltip(const std::wstring& text) noexcept {
    constexpr std::size_t kTipCapacity = sizeof(icon_.szTip) / sizeof(icon_.szTip[0]);
    const std::size_t length = std::min(text.size(), kTipCapacity - 1);
    // Compare before overwriting: the tooltip is refreshed on every foreground
    // change, and an unchanged string means a blocking NIM_MODIFY into Explorer
    // while Explorer may be busy starting the application that just came
    // forward (measured 2026-09-11).
    wchar_t updated[kTipCapacity]{};
    if (length == 0) {
        wcscpy_s(updated, L"Ledge Windows");
    } else {
        wcsncpy_s(updated, kTipCapacity, text.c_str(), length);
    }
    if (wcscmp(updated, icon_.szTip) == 0) return;
    wcscpy_s(icon_.szTip, updated);

    if (!registered_ || tooltipSuppressed_) return;

    NOTIFYICONDATAW update = icon_;
    update.uFlags = NIF_TIP | NIF_SHOWTIP;
    if ((icon_.uFlags & NIF_GUID) != 0) update.uFlags |= NIF_GUID;
    if (!Shell_NotifyIconW(NIM_MODIFY, &update)) {
        Log(L"Shell_NotifyIconW(NIM_MODIFY tooltip) failed: %lu", GetLastError());
    }
}

bool Tray::GetRect(RECT& rect) const noexcept {
    if (!registered_ || !icon_.hWnd) return false;
    NOTIFYICONIDENTIFIER identifier{};
    identifier.cbSize = sizeof(identifier);
    identifier.hWnd = icon_.hWnd;
    identifier.uID = icon_.uID;
    if ((icon_.uFlags & NIF_GUID) != 0) identifier.guidItem = icon_.guidItem;
    return Shell_NotifyIconGetRect(&identifier, &rect) == S_OK;
}

bool Tray::SuppressTooltip() noexcept {
    if (!registered_ || tooltipSuppressed_) return true;
    NOTIFYICONDATAW update = icon_;
    update.uFlags = NIF_TIP;
    if ((icon_.uFlags & NIF_GUID) != 0) update.uFlags |= NIF_GUID;
    update.szTip[0] = L'\0';
    if (!Shell_NotifyIconW(NIM_MODIFY, &update)) {
        Log(L"Shell_NotifyIconW(NIM_MODIFY hide tooltip) failed: %lu", GetLastError());
        return false;
    }
    tooltipSuppressed_ = true;
    return true;
}

void Tray::RestoreTooltip() noexcept {
    if (!registered_ || !tooltipSuppressed_) return;
    NOTIFYICONDATAW update = icon_;
    update.uFlags = NIF_TIP | NIF_SHOWTIP;
    if ((icon_.uFlags & NIF_GUID) != 0) update.uFlags |= NIF_GUID;
    if (!Shell_NotifyIconW(NIM_MODIFY, &update)) {
        Log(L"Shell_NotifyIconW(NIM_MODIFY restore tooltip) failed: %lu", GetLastError());
        return;
    }
    tooltipSuppressed_ = false;
}

void Tray::SetFocus() {
    if (!registered_ || !icon_.hWnd) return;
    if (!Shell_NotifyIconW(NIM_SETFOCUS, &icon_)) {
        Log(L"Shell_NotifyIconW(NIM_SETFOCUS) failed: %lu", GetLastError());
    }
}

void Tray::Destroy() {
    if (icon_.hWnd && registered_) {
        SetLastError(ERROR_SUCCESS);
        if (!Shell_NotifyIconW(NIM_DELETE, &icon_)) {
            Log(L"Shell_NotifyIconW(NIM_DELETE) failed during shutdown: %lu",
                GetLastError());
        }
    }
    registered_ = false;
    version4Callbacks_ = false;
    tooltipSuppressed_ = false;
    icon_.hWnd = nullptr;
    if (iconHandle_ && ownsIcon_) {
        DestroyIcon(iconHandle_);
    }
    iconHandle_ = nullptr;
    ownsIcon_ = false;
    icon_.hIcon = nullptr;
    icon_.uFlags = 0;
    owner_ = nullptr;
}

// Kept local to make the shell callback contract explicit. App handles the
// callback message and owns the popup menu lifecycle.
static_assert(kTrayMessage == WM_APP + 10);

}

#pragma once

#include <windows.h>

#include <filesystem>
#include <optional>
#include <string>
#include <vector>

#include "ledge/core.hpp"

namespace ledge::native {

// Windows keeps the same user-facing interaction contract as macOS, but uses
// a small platform-native key/value store instead of UserDefaults. The file is
// deliberately separate from rescue records: changing a slider must never
// delete the only record that can bring a hidden window back.
class AppConfig final {
public:
    enum class LoadStatus {
        loaded,
        missing,
        unreadable,
    };

    int hoverDelayMs = 150;
    double hoverToleranceX = 12.0;
    double hoverToleranceY = 12.0;
    int collapseDwellMs = 220;
    int slideDurationMs = 220;
    ledge::core::AnimationStyle animationStyle = ledge::core::AnimationStyle::classic;

    bool indicatorShowTab = true;
    double indicatorOpacity = 1.0;
    // Size of the collapsed icon-only edge surface in logical pixels.
    double indicatorIconSize = 32.0;
    // Legacy compatibility field. It is still serialized for older builds but
    // no longer affects the default icon-only indicator surface.
    double indicatorRailWidth = 3.0;
    bool indicatorUsesCustomColor = false;
    // Rings a pinned window in its accent so it reads as pinned from afar.
    bool pinnedWindowOutline = false;
    std::wstring indicatorCustomColor = L"#0A84FF";
    struct AppIndicatorColor {
        std::wstring processPath;
        std::wstring color;
    };
    std::vector<AppIndicatorColor> appIndicatorColors;

    bool revealHotkeyEnabled = true;
    UINT revealHotkeyModifiers = MOD_CONTROL | MOD_ALT;
    UINT revealHotkeyVirtualKey = 'S';
    bool stowHotkeyEnabled = true;
    UINT stowHotkeyModifiers = MOD_CONTROL | MOD_ALT;
    UINT stowHotkeyVirtualKey = VK_OEM_5;

    bool launchAtLogin = false;
    std::wstring language = L"system";
    // never | everyLaunch | weekly, the same values as macOS.
    std::wstring updateCheckFrequency = L"weekly";

    // Windows has no reliable bundle identifier for every classic desktop
    // application. Persist fully-qualified executable paths instead. An empty
    // list deliberately means drag-to-edge never takes over a window; the
    // global stow hotkey remains an explicit, temporary action.
    std::vector<std::wstring> managedProcessPaths;

    // Applications Ledge has explicitly stowed at least once (tray row, global
    // stow hotkey, or the companion's "stow the window from before Settings"
    // action). This list is native-owned: the settings companion reads it to
    // offer a per-application indicator colour and never writes it back,
    // because an explicit stow must stay temporary and must never silently
    // join managedProcessPaths. Newest entry last; Clamp() keeps it bounded.
    std::vector<std::wstring> knownAppPaths;

    LoadStatus LoadWithStatus(const std::filesystem::path& path);
    // Parse the same versioned key/value format used on disk without touching
    // the registry. The native host uses this for a candidate submitted by
    // the WinUI settings companion, keeping runtime side effects centralized
    // in App::ApplyConfig().
    bool LoadSerialized(const std::wstring& serialized);
    bool Load(const std::filesystem::path& path);
    bool Save(const std::filesystem::path& path) const;
    void ResetInteraction();

    bool IsManagedProcessPath(const std::wstring& path) const noexcept;
    // Returns false only when the supplied path is not a safe executable-path
    // value for the config format. Adding an already-managed path is a
    // successful no-op.
    bool AddManagedProcessPath(const std::wstring& path);

    // knownAppPaths accessors. Recording an already-known path is a successful
    // no-op; the caller only cares whether anything new was added.
    bool IsKnownAppPath(const std::wstring& path) const noexcept;
    bool RememberKnownAppPath(const std::wstring& path);

    COLORREF IndicatorColor() const noexcept;
    // Application override, then global custom color; nullopt means icon automatic.
    std::optional<COLORREF> ConfiguredIndicatorColor(const std::wstring& path) const;
    static std::filesystem::path DefaultPath();
    static const wchar_t* AnimationStyleName(ledge::core::AnimationStyle style) noexcept;
    static std::optional<ledge::core::AnimationStyle> ParseAnimationStyle(
        const std::wstring& value) noexcept;

private:
    static AppConfig Defaults() noexcept;
};

bool IsLaunchAtLoginEnabled() noexcept;
bool SetLaunchAtLoginEnabled(bool enabled) noexcept;

} // namespace ledge::native

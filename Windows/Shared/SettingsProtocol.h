#pragma once

#include <windows.h>

#include <cstddef>

namespace ledge::settings_protocol {

// WM_COPYDATA is intentionally used only for the small, synchronous settings
// command surface. The native process remains the only writer of AppConfig;
// the WinUI companion never writes the INI or touches runtime side effects.
constexpr ULONG_PTR kCopyDataId = 0x4C454447; // "LEDG"
constexpr wchar_t kApplyPrefix[] = L"LEDGE_SETTINGS_APPLY_V1\n";
constexpr wchar_t kResetCommand[] = L"LEDGE_SETTINGS_RESET_V1";
constexpr wchar_t kAddForegroundManagedAppCommand[] =
    L"LEDGE_SETTINGS_ADD_FOREGROUND_MANAGED_APP_V1";
// Stows the window that was frontmost before the settings companion (or the
// tray menu) took the foreground. Opening Settings makes Ledge itself the
// foreground window, so "stow what I was using" is unanswerable at click
// time; native answers it from the same last-usable-foreground capture the
// tray row and the global stow hotkey already use. This never opts an
// application into automatic takeover.
constexpr wchar_t kStowPreviousForegroundCommand[] =
    L"LEDGE_SETTINGS_STOW_PREVIOUS_FOREGROUND_V1";
// Asks what the most recent settings command actually did. The apply command
// itself keeps answering with a plain Boolean, so a companion that predates
// this query still reads success/failure exactly as before; this command is
// how a current companion learns *why* a write was refused.
constexpr wchar_t kApplyStatusCommand[] = L"LEDGE_SETTINGS_APPLY_STATUS_V1";
constexpr std::size_t kMaxPayloadBytes = 64 * 1024;

// Outcome of the last settings command, reported through kApplyStatusCommand.
// Only a value the user's own change depends on may reject a write: a hotkey
// another application has taken (or a Run entry a policy owns) is a warning,
// because the previous value stays live and nothing the user can see becomes
// untrue. `none` means no settings command has been recorded yet.
enum class SettingsApplyResult : ULONG_PTR {
    none = 0,
    applied = 1,
    appliedHotkeysUnavailable = 2,
    appliedLaunchAtLoginUnavailable = 3,
    // Rejections: nothing was committed, so the companion must not present the
    // submitted values as live.
    rejectedNotReady = 4,
    rejectedMalformedPayload = 5,
    rejectedHotkeyConflict = 6,
    rejectedHotkeyRegistration = 7,
    rejectedLaunchAtLogin = 8,
    rejectedConfigSave = 9,
};

inline bool SettingsApplySucceeded(SettingsApplyResult result) noexcept {
    return result == SettingsApplyResult::applied ||
           result == SettingsApplyResult::appliedHotkeysUnavailable ||
           result == SettingsApplyResult::appliedLaunchAtLoginUnavailable;
}

inline bool IsPayloadWellFormed(const COPYDATASTRUCT* data) noexcept {
    return data != nullptr && data->lpData != nullptr && data->cbData >= sizeof(wchar_t) &&
           data->cbData <= kMaxPayloadBytes && data->cbData % sizeof(wchar_t) == 0;
}

// Reply to kStowPreviousForegroundCommand. A Boolean alone could not separate
// "this build understands the request but had no window to stow" from "this
// build does not know the request at all", which is what a native older than
// this command answers (0). A current companion must keep that unsupported
// case honest instead of reporting a stow that never happened.
enum class StowPreviousForegroundResult : ULONG_PTR {
    unsupported = 0,
    // The remembered window is now stowed: a fresh session, an explicit
    // collapse of that same window, or an idempotent no-op because it was
    // already stowed. All three mean "the window you were using is away".
    stowed = 1,
    // Ledge has no remembered external foreground window, or the one it
    // remembers is gone or is no longer usable. The companion must say so
    // rather than guessing at some other window.
    noUsableTarget = 2,
};

} // namespace ledge::settings_protocol

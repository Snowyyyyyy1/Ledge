#pragma once

#include <windows.h>

#include <atomic>
#include <mutex>

namespace ledge::native {

// Mirrors macOS UpdateCheckFrequency. Ledge owns this preference, so it
// replaces WinSparkle's own second-launch "check automatically?" prompt.
enum class UpdateCheckFrequency { never, everyLaunch, weekly };

// Thin, config-gated wrapper around WinSparkle (the Windows counterpart of
// Sparkle; Ed25519 key and appcast format are shared with the macOS build).
//
// The update channel is only usable when the build carries both an appcast URL
// and an EdDSA public key (injected at release time by
// .github/workflows/windows-release.yml). Development / VM builds leave both
// empty, and every operation here becomes a no-op reporting "unavailable" —
// the same gate the macOS UpdaterService uses when its public key is empty.
//
// WinSparkle is optional at the CMake level (LEDGE_WINSPARKLE_FOUND): when the
// release .dll/.lib are not fetched into the build, this compiles to stubs so
// a native build without the update dependency still succeeds.
class Update final {
public:
    // True when this build carries a usable update channel.
    static bool Available();

    // The private message is posted by WinSparkle's worker callback and
    // handled by App's message-loop thread before normal shutdown begins.
    static constexpr UINT kShutdownRequestMessage = WM_APP + 105;

    // Configure + start WinSparkle. Call once after the tray / message window
    // is up (WinSparkle may show its update UI soon after this call). No-op
    // when the channel is unavailable. Safe to call more than once.
    static void Init(HWND messageWindow, bool shutdownAllowed, UpdateCheckFrequency frequency);

    // Update the thread-safe state consulted by WinSparkle before it launches
    // the installer. Call this from the native message-loop thread.
    static void SetShutdownAllowed(bool allowed);

    // Reserve the Settings launch slot. This closes the race between
    // WinSparkle's can_shutdown callback and a concurrent Settings click.
    static bool TryBeginSettingsLaunch();

    // True after WinSparkle has approved this update handoff and before the
    // native message loop consumes the shutdown request.
    static bool ShutdownHandoffApproved();

    // Stop WinSparkle. Call during normal shutdown.
    static void Cleanup();

    // Trigger a user-visible check and install any available update (tray menu
    // "检查并安装更新…").
    static void CheckWithUI();

    // Apply a frequency changed in Settings without restarting. The extra
    // check of "every launch" runs only from Init, as on macOS.
    static void SetCheckFrequency(UpdateCheckFrequency frequency);

private:
    static void ApplyCheckFrequency(UpdateCheckFrequency frequency);
    static void __cdecl ReportError();
    static void __cdecl ReportCancelled();
    static int __cdecl CanShutdown();
    static void __cdecl RequestShutdown();

    static bool initialized_;
    static std::atomic<bool> shutdownAllowed_;
    static std::atomic<bool> installerLaunchObserved_;
    static std::atomic<HWND> messageWindow_;
    static std::mutex stateMutex_;
    static bool shutdownHandoffApproved_;
    static bool shutdownRequestPosted_;
};

}

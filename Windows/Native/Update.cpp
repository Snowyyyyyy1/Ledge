#include "Update.h"

#include "Log.h"
#include "version.h"
#include "update_config.h"

#ifdef LEDGE_WINSPARKLE_FOUND
#include <winsparkle.h>
#endif

namespace ledge::native {

bool Update::initialized_ = false;
std::atomic<bool> Update::shutdownAllowed_{false};
std::atomic<bool> Update::installerLaunchObserved_{false};
std::atomic<HWND> Update::messageWindow_{nullptr};
std::mutex Update::stateMutex_;
bool Update::shutdownHandoffApproved_ = false;
bool Update::shutdownRequestPosted_ = false;

bool Update::Available() {
#ifdef LEDGE_WINSPARKLE_FOUND
    return LEDGE_UPDATE_APPCAST_URL[0] != '\0' &&
           LEDGE_UPDATE_EDDSA_PUB_KEY[0] != '\0';
#else
    return false;
#endif
}

void Update::Init(HWND messageWindow, bool shutdownAllowed, UpdateCheckFrequency frequency) {
    if (initialized_) return;

#ifdef LEDGE_WINSPARKLE_FOUND
    if (!Available()) {
        Log(L"Update channel unavailable: this build has no appcast URL / EdDSA key");
        return;
    }
    messageWindow_.store(messageWindow, std::memory_order_release);
    shutdownAllowed_.store(shutdownAllowed, std::memory_order_release);
    {
        std::lock_guard lock(stateMutex_);
        shutdownHandoffApproved_ = false;
        shutdownRequestPosted_ = false;
        installerLaunchObserved_.store(false, std::memory_order_release);
    }
    win_sparkle_set_app_details(L"Ledge", L"Ledge", LEDGE_WINDOWS_VERSION_W);
    win_sparkle_set_appcast_url(LEDGE_UPDATE_APPCAST_URL);
    win_sparkle_set_eddsa_public_key(LEDGE_UPDATE_EDDSA_PUB_KEY);
    // WinSparkle invokes these callbacks from its worker/UI threads. Keep the
    // handoff state short-lived and thread-safe; only post a message from the
    // request callback, while all window restoration and process exit stays on
    // App's thread.
    win_sparkle_set_error_callback(&Update::ReportError);
    win_sparkle_set_update_cancelled_callback(&Update::ReportCancelled);
    win_sparkle_set_can_shutdown_callback(&Update::CanShutdown);
    win_sparkle_set_shutdown_request_callback(&Update::RequestShutdown);
    // Settings owns the automatic-check preference (default weekly, as on
    // macOS). Setting it before init also suppresses WinSparkle's own
    // second-launch prompt, which would otherwise ask the same question.
    ApplyCheckFrequency(frequency);
    win_sparkle_init();
    initialized_ = true;
    // WinSparkle schedules no shorter than hourly; "every launch" adds the
    // launch check explicitly, like Sparkle on macOS.
    if (frequency == UpdateCheckFrequency::everyLaunch) win_sparkle_check_update_without_ui();
    Log(L"WinSparkle initialized (version %hs, appcast %hs)",
        LEDGE_WINDOWS_VERSION, LEDGE_UPDATE_APPCAST_URL);
#else
    (void)messageWindow;
    (void)shutdownAllowed;
    (void)frequency;
    Log(L"WinSparkle is not linked into this build; update channel unavailable");
#endif
}

void Update::Cleanup() {
#ifdef LEDGE_WINSPARKLE_FOUND
    if (!initialized_) return;
    shutdownAllowed_.store(false, std::memory_order_release);
    win_sparkle_cleanup();
    initialized_ = false;
    messageWindow_.store(nullptr, std::memory_order_release);
    {
        std::lock_guard lock(stateMutex_);
        shutdownHandoffApproved_ = false;
        shutdownRequestPosted_ = false;
        installerLaunchObserved_.store(false, std::memory_order_release);
    }
#endif
}

void Update::CheckWithUI() {
#ifdef LEDGE_WINSPARKLE_FOUND
    if (!initialized_) return;
    {
        std::lock_guard lock(stateMutex_);
        if (shutdownHandoffApproved_ ||
            installerLaunchObserved_.load(std::memory_order_acquire)) {
            Log(L"WinSparkle update flow already handed off to an installer");
            return;
        }
        // A cancelled or failed check may leave the callback marker set while
        // the resident remains open. Clear it before the next explicit flow.
        shutdownRequestPosted_ = false;
    }
    // The tray action is an explicit user request, so remove the second
    // confirmation step: check, download, launch the silent NSIS installer,
    // then let the shutdown callback take the normal restore/relaunch path.
    Log(L"WinSparkle manual update flow started (check/download)");
    win_sparkle_check_update_with_ui_and_install();
#endif
}

void Update::SetShutdownAllowed(bool allowed) {
#ifdef LEDGE_WINSPARKLE_FOUND
    if (!initialized_) return;
    std::lock_guard lock(stateMutex_);
    shutdownAllowed_.store(allowed, std::memory_order_release);
#else
    (void)allowed;
#endif
}

bool Update::TryBeginSettingsLaunch() {
#ifdef LEDGE_WINSPARKLE_FOUND
    if (!initialized_) return true;
    std::lock_guard lock(stateMutex_);
    if (shutdownHandoffApproved_ ||
        installerLaunchObserved_.load(std::memory_order_acquire)) {
        return false;
    }
    shutdownAllowed_.store(false, std::memory_order_release);
#endif
    return true;
}

bool Update::ShutdownHandoffApproved() {
#ifdef LEDGE_WINSPARKLE_FOUND
    if (!initialized_) return false;
    std::lock_guard lock(stateMutex_);
    return shutdownHandoffApproved_;
#else
    return false;
#endif
}

int __cdecl Update::CanShutdown() {
#ifdef LEDGE_WINSPARKLE_FOUND
    const HWND messageWindow = messageWindow_.load(std::memory_order_acquire);
    std::lock_guard lock(stateMutex_);
    if (messageWindow == nullptr ||
        !shutdownAllowed_.load(std::memory_order_acquire) ||
        shutdownHandoffApproved_ ||
        installerLaunchObserved_.load(std::memory_order_acquire)) {
        return FALSE;
    }
    // Keep the approval under the same lock used by Settings launch. If the
    // user clicks Settings first, this callback sees the closed gate; if this
    // callback wins first, OpenSettings refuses to start a new companion.
    shutdownHandoffApproved_ = true;
    return TRUE;
#else
    return FALSE;
#endif
}

void __cdecl Update::ReportError() {
#ifdef LEDGE_WINSPARKLE_FOUND
    // WinSparkle does not expose a structured error payload through this
    // callback. Before the installer handoff, this is the useful boundary for
    // check/download/signature/installer-preparation failures. Do not turn it
    // into a maintenance exit code or imply that it explains a partial file.
    bool installerLaunchObserved = false;
    {
        std::lock_guard lock(stateMutex_);
        installerLaunchObserved =
            installerLaunchObserved_.load(std::memory_order_acquire);
        if (!installerLaunchObserved) {
            shutdownHandoffApproved_ = false;
            shutdownRequestPosted_ = false;
        }
    }
    if (!installerLaunchObserved) {
        Log(L"WinSparkle reported an update error during check/download/signature verification or installer preparation; no installer shutdown request was observed");
    } else {
        Log(L"WinSparkle reported an update error after installer shutdown handoff");
    }
#endif
}

void __cdecl Update::ReportCancelled() {
#ifdef LEDGE_WINSPARKLE_FOUND
    bool installerLaunchObserved = false;
    {
        std::lock_guard lock(stateMutex_);
        installerLaunchObserved =
            installerLaunchObserved_.load(std::memory_order_acquire);
        if (!installerLaunchObserved) {
            shutdownHandoffApproved_ = false;
            shutdownRequestPosted_ = false;
        }
    }
    if (!installerLaunchObserved) {
        Log(L"WinSparkle update flow was cancelled before installer shutdown handoff");
    } else {
        Log(L"WinSparkle reported cancellation after installer shutdown handoff");
    }
#endif
}

void __cdecl Update::RequestShutdown() {
#ifdef LEDGE_WINSPARKLE_FOUND
    {
        std::lock_guard lock(stateMutex_);
        if (shutdownRequestPosted_) return;
        shutdownRequestPosted_ = true;
        installerLaunchObserved_.store(true, std::memory_order_release);
    }

    const HWND messageWindow = messageWindow_.load(std::memory_order_acquire);
    if (!messageWindow) {
        Log(L"WinSparkle launched the installer but no native message window is available");
    } else if (!PostMessageW(messageWindow, kShutdownRequestMessage, 0, 0)) {
        Log(L"WinSparkle could not post its shutdown request: %lu", GetLastError());
    } else {
        Log(L"WinSparkle launched the installer and requested native shutdown");
    }
#endif
}

void Update::SetCheckFrequency(UpdateCheckFrequency frequency) {
    if (!initialized_) return;
    ApplyCheckFrequency(frequency);
}

void Update::ApplyCheckFrequency(UpdateCheckFrequency frequency) {
#ifdef LEDGE_WINSPARKLE_FOUND
    win_sparkle_set_automatic_check_for_updates(
        frequency == UpdateCheckFrequency::never ? 0 : 1);
    if (frequency != UpdateCheckFrequency::never) {
        win_sparkle_set_update_check_interval(
            frequency == UpdateCheckFrequency::weekly ? 7 * 24 * 60 * 60 : 60 * 60);
    }
    Log(L"Automatic update checks: %ls",
        frequency == UpdateCheckFrequency::never ? L"never"
        : frequency == UpdateCheckFrequency::everyLaunch ? L"every launch" : L"weekly");
#else
    (void)frequency;
#endif
}

}

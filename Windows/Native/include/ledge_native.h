#pragma once

#include <stdint.h>
#include <windows.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LEDGE_NATIVE_ABI_VERSION 1u
#define LEDGE_NATIVE_CALL __cdecl

#if defined(LEDGE_NATIVE_BUILD)
#define LEDGE_NATIVE_EXPORT __declspec(dllexport)
#else
#define LEDGE_NATIVE_EXPORT __declspec(dllimport)
#endif

typedef struct LedgeNativeHandle LedgeNativeHandle;

typedef enum LedgeNativeResult {
    LEDGE_NATIVE_OK = 0,
    LEDGE_NATIVE_INVALID_ARGUMENT = 1,
    LEDGE_NATIVE_NOT_READY = 2,
    LEDGE_NATIVE_ALREADY_RUNNING = 3,
    LEDGE_NATIVE_STOPPING = 4,
    LEDGE_NATIVE_TIMEOUT = 5,
    LEDGE_NATIVE_REJECTED = 6,
    LEDGE_NATIVE_INTERNAL_ERROR = 7,
} LedgeNativeResult;

typedef enum LedgeNativeEvent {
    LEDGE_NATIVE_EVENT_SETTINGS_REQUESTED = 1,
    LEDGE_NATIVE_EVENT_SETTINGS_REGISTERED = 2,
    LEDGE_NATIVE_EVENT_SETTINGS_UNREGISTERED = 3,
    LEDGE_NATIVE_EVENT_NATIVE_STOPPED = 4,
    LEDGE_NATIVE_EVENT_ERROR = 5,
    // The WinUI host must close/flush settings asynchronously, then call
    // unregister_settings_window. Native shutdown remains blocked until that
    // happens.
    LEDGE_NATIVE_EVENT_SETTINGS_CLOSE_REQUESTED = 6,
} LedgeNativeEvent;

typedef struct LedgeNativeHostCallbacks {
    // Set to sizeof(LedgeNativeHostCallbacks). Older hosts may provide a
    // smaller size when only the prefix fields are known.
    uint32_t struct_size;
    void* user_data;
    void (LEDGE_NATIVE_CALL* on_event)(
        void* user_data,
        LedgeNativeEvent event,
        const char* message_utf8);
} LedgeNativeHostCallbacks;

LEDGE_NATIVE_EXPORT uint32_t LEDGE_NATIVE_CALL
ledge_native_get_abi_version(void);

LEDGE_NATIVE_EXPORT LedgeNativeHandle* LEDGE_NATIVE_CALL
ledge_native_create(
    const LedgeNativeHostCallbacks* callbacks,
    const wchar_t* config_path);

// Blocks until the native message loop exits. The WinUI host owns the thread
// that calls this function and must not call any destroy operation from it.
LEDGE_NATIVE_EXPORT LedgeNativeResult LEDGE_NATIVE_CALL
ledge_native_run(LedgeNativeHandle* handle);

LEDGE_NATIVE_EXPORT LedgeNativeResult LEDGE_NATIVE_CALL
ledge_native_request_stop(LedgeNativeHandle* handle);

LEDGE_NATIVE_EXPORT LedgeNativeResult LEDGE_NATIVE_CALL
ledge_native_request_settings(LedgeNativeHandle* handle);

// Returns NULL until all Initialize gates (config, rescue state, hooks, and
// tray/window setup) have succeeded on the dedicated native thread. It also
// returns NULL once native shutdown has started.
LEDGE_NATIVE_EXPORT HWND LEDGE_NATIVE_CALL
ledge_native_get_message_window(LedgeNativeHandle* handle);

// Registration is validated on the native message thread. HWND and PID must
// identify the exact WinUI settings window and its owning process. The UI
// readiness property is presentation-only and is not a registration gate.
LEDGE_NATIVE_EXPORT LedgeNativeResult LEDGE_NATIVE_CALL
ledge_native_register_settings_window(
    LedgeNativeHandle* handle,
    HWND settings_window,
    DWORD process_id);

LEDGE_NATIVE_EXPORT LedgeNativeResult LEDGE_NATIVE_CALL
ledge_native_unregister_settings_window(
    LedgeNativeHandle* handle,
    HWND settings_window,
    DWORD process_id);

LEDGE_NATIVE_EXPORT int LEDGE_NATIVE_CALL
ledge_native_is_settings_open(LedgeNativeHandle* handle);

// Waits for an active run to finish before releasing native state. The host
// must serialize every ABI call against destroy and must not call destroy from
// the thread currently executing ledge_native_run; that would self-deadlock.
// A timed-out wait retains the handle rather than freeing state under a live
// native thread.
LEDGE_NATIVE_EXPORT void LEDGE_NATIVE_CALL
ledge_native_destroy(LedgeNativeHandle* handle);

#ifdef __cplusplus
}
#endif

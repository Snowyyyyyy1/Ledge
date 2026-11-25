#include "include/ledge_native.h"

#include "App.h"
#include "Log.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstddef>
#include <memory>
#include <mutex>
#include <string>

namespace {

constexpr std::size_t kCallbacksOnEventEnd =
    offsetof(LedgeNativeHostCallbacks, on_event) +
    sizeof(((LedgeNativeHostCallbacks*)nullptr)->on_event);

struct LedgeNativeHandleState {
    std::mutex mutex;
    std::condition_variable runFinished;
    std::unique_ptr<ledge::native::App> app;
    LedgeNativeHostCallbacks callbacks{};
    std::wstring configPath;
    bool runActive = false;
    bool runCompleted = false;
    DWORD runThreadId = 0;
    std::atomic<bool> settingsOpen{false};
};

HINSTANCE RuntimeModule() noexcept {
    HMODULE module = nullptr;
    const auto address = reinterpret_cast<LPCWSTR>(
        reinterpret_cast<const void*>(&ledge_native_get_abi_version));
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                            address, &module)) {
        return nullptr;
    }
    return module;
}

void LEDGE_NATIVE_CALL ForwardEvent(
    void* userData,
    unsigned eventCode,
    const char* messageUtf8) noexcept {
    auto* state = static_cast<LedgeNativeHandleState*>(userData);
    if (!state) return;
    if (eventCode == LEDGE_NATIVE_EVENT_SETTINGS_REGISTERED) {
        state->settingsOpen.store(true, std::memory_order_release);
    } else if (eventCode == LEDGE_NATIVE_EVENT_SETTINGS_UNREGISTERED) {
        state->settingsOpen.store(false, std::memory_order_release);
    }

    LedgeNativeHostCallbacks callbacks{};
    {
        std::lock_guard lock(state->mutex);
        callbacks = state->callbacks;
    }
    if (!callbacks.on_event) return;
    try {
        callbacks.on_event(callbacks.user_data,
                           static_cast<LedgeNativeEvent>(eventCode),
                           messageUtf8 ? messageUtf8 : "");
    } catch (...) {
        OutputDebugStringW(L"LedgeNative host callback threw; exception contained\n");
    }
}

LedgeNativeResult RunResult(int nativeResult) noexcept {
    return nativeResult == EXIT_SUCCESS ? LEDGE_NATIVE_OK : LEDGE_NATIVE_INTERNAL_ERROR;
}

struct RunCompletion final {
    LedgeNativeHandleState* state;
    ~RunCompletion() noexcept {
        if (!state) return;
        try {
            std::lock_guard lock(state->mutex);
            state->runActive = false;
            state->runCompleted = true;
            state->runThreadId = 0;
            state->runFinished.notify_all();
        } catch (...) {
            OutputDebugStringW(L"LedgeNative could not publish run completion\n");
        }
    }
};

}  // namespace

struct LedgeNativeHandle : LedgeNativeHandleState {};

extern "C" {

uint32_t LEDGE_NATIVE_CALL ledge_native_get_abi_version(void) {
    return LEDGE_NATIVE_ABI_VERSION;
}

LedgeNativeHandle* LEDGE_NATIVE_CALL ledge_native_create(
    const LedgeNativeHostCallbacks* callbacks,
    const wchar_t* configPath) {
    try {
        if (!callbacks || !configPath || callbacks->struct_size < kCallbacksOnEventEnd) {
            return nullptr;
        }
        auto state = std::make_unique<LedgeNativeHandle>();
        state->configPath = configPath;
        state->callbacks.struct_size = sizeof(LedgeNativeHostCallbacks);
        state->callbacks.user_data = callbacks->user_data;
        state->callbacks.on_event = callbacks->on_event;
        state->app = std::make_unique<ledge::native::App>();
        return state.release();
    } catch (...) {
        return nullptr;
    }
}

LedgeNativeResult LEDGE_NATIVE_CALL ledge_native_run(LedgeNativeHandle* handle) {
    if (!handle) return LEDGE_NATIVE_INVALID_ARGUMENT;
    try {
        std::unique_lock lock(handle->mutex);
        if (!handle->app) return LEDGE_NATIVE_REJECTED;
        if (handle->runActive) return LEDGE_NATIVE_ALREADY_RUNNING;
        if (handle->runCompleted) return LEDGE_NATIVE_REJECTED;
        handle->runActive = true;
        handle->runThreadId = GetCurrentThreadId();
        RunCompletion completion{handle};
        auto* app = handle->app.get();
        const auto configPath = handle->configPath;
        lock.unlock();

        int nativeResult = EXIT_FAILURE;
        try {
            const HINSTANCE module = RuntimeModule();
            if (!module) {
                OutputDebugStringW(L"LedgeNative could not resolve its DLL module handle\n");
            } else {
                nativeResult = app->RunEmbedded(
                    configPath,
                    ledge::native::App::EmbeddedCallbacks{
                        .onEvent = ForwardEvent,
                        .userData = handle,
                    },
                    module);
            }
        } catch (...) {
            ledge::native::Log(L"Unhandled exception escaped native embedded runtime");
        }
        ForwardEvent(handle, LEDGE_NATIVE_EVENT_NATIVE_STOPPED,
                     nativeResult == EXIT_SUCCESS ? "" : "native runtime exited with failure");

        return RunResult(nativeResult);
    } catch (...) {
        return LEDGE_NATIVE_INTERNAL_ERROR;
    }
}

LedgeNativeResult LEDGE_NATIVE_CALL ledge_native_request_stop(LedgeNativeHandle* handle) {
    if (!handle) return LEDGE_NATIVE_INVALID_ARGUMENT;
    try {
        std::unique_lock lock(handle->mutex);
        if (!handle->app || !handle->runActive) return LEDGE_NATIVE_NOT_READY;
        auto* app = handle->app.get();
        lock.unlock();
        return app->RequestEmbeddedStop()
                   ? LEDGE_NATIVE_STOPPING
                   : LEDGE_NATIVE_NOT_READY;
    } catch (...) {
        return LEDGE_NATIVE_INTERNAL_ERROR;
    }
}

LedgeNativeResult LEDGE_NATIVE_CALL ledge_native_request_settings(LedgeNativeHandle* handle) {
    if (!handle) return LEDGE_NATIVE_INVALID_ARGUMENT;
    try {
        std::unique_lock lock(handle->mutex);
        if (!handle->app || !handle->runActive) return LEDGE_NATIVE_NOT_READY;
        auto* app = handle->app.get();
        lock.unlock();
        return app->RequestEmbeddedSettings()
                   ? LEDGE_NATIVE_OK
                   : LEDGE_NATIVE_NOT_READY;
    } catch (...) {
        return LEDGE_NATIVE_INTERNAL_ERROR;
    }
}

HWND LEDGE_NATIVE_CALL ledge_native_get_message_window(LedgeNativeHandle* handle) {
    if (!handle) return nullptr;
    try {
        std::lock_guard lock(handle->mutex);
        return handle->app ? handle->app->EmbeddedMessageWindow() : nullptr;
    } catch (...) {
        return nullptr;
    }
}

LedgeNativeResult LEDGE_NATIVE_CALL ledge_native_register_settings_window(
    LedgeNativeHandle* handle,
    HWND settingsWindow,
    DWORD processId) {
    if (!handle || !settingsWindow || processId == 0) return LEDGE_NATIVE_INVALID_ARGUMENT;
    try {
        std::unique_lock lock(handle->mutex);
        if (!handle->app || !handle->runActive) return LEDGE_NATIVE_NOT_READY;
        auto* app = handle->app.get();
        lock.unlock();
        return app->RegisterEmbeddedSettingsWindow(settingsWindow, processId)
                   ? LEDGE_NATIVE_OK
                   : LEDGE_NATIVE_REJECTED;
    } catch (...) {
        return LEDGE_NATIVE_INTERNAL_ERROR;
    }
}

LedgeNativeResult LEDGE_NATIVE_CALL ledge_native_unregister_settings_window(
    LedgeNativeHandle* handle,
    HWND settingsWindow,
    DWORD processId) {
    if (!handle || !settingsWindow || processId == 0) return LEDGE_NATIVE_INVALID_ARGUMENT;
    try {
        std::unique_lock lock(handle->mutex);
        if (!handle->app || !handle->runActive) return LEDGE_NATIVE_NOT_READY;
        auto* app = handle->app.get();
        lock.unlock();
        return app->UnregisterEmbeddedSettingsWindow(settingsWindow, processId)
                   ? LEDGE_NATIVE_OK
                   : LEDGE_NATIVE_REJECTED;
    } catch (...) {
        return LEDGE_NATIVE_INTERNAL_ERROR;
    }
}

int LEDGE_NATIVE_CALL ledge_native_is_settings_open(LedgeNativeHandle* handle) {
    if (!handle) return 0;
    try {
        std::lock_guard lock(handle->mutex);
        return handle->settingsOpen.load(std::memory_order_acquire) ? 1 : 0;
    } catch (...) {
        return 0;
    }
}

void LEDGE_NATIVE_CALL ledge_native_destroy(LedgeNativeHandle* handle) {
    if (!handle) return;
    try {
        std::unique_lock lock(handle->mutex);
        if (handle->runActive) {
            if (handle->runThreadId == GetCurrentThreadId()) return;
            auto* app = handle->app.get();
            lock.unlock();
            if (app) (void)app->RequestEmbeddedStop();
            lock.lock();
            if (!handle->runFinished.wait_for(
                    lock, std::chrono::seconds(30),
                    [handle] { return !handle->runActive; })) {
                OutputDebugStringW(L"LedgeNative destroy timed out waiting for the run thread; handle retained\n");
                return;
            }
        }
        handle->app.reset();
        lock.unlock();
        delete handle;
    } catch (...) {
        // Destruction is best-effort and must never cross the C ABI boundary.
    }
}

}  // extern "C"

#include "Log.h"

#include <windows.h>

#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>

namespace {

std::filesystem::path LogPath() {
    std::wstring value(32768, L'\0');
    const DWORD length = GetEnvironmentVariableW(
        L"LOCALAPPDATA", value.data(), static_cast<DWORD>(value.size()));
    if (length == 0 || length >= value.size()) return {};
    value.resize(length);
    return std::filesystem::path(value) / L"Ledge" / L"Ledge.log";
}

// A repeating failure path must not grow the log without bound. One previous
// generation is kept as Ledge.log.1, so a report still carries the history
// leading up to the rotation.
constexpr std::uintmax_t kMaxLogBytes = 4u * 1024u * 1024u;
constexpr unsigned kSizeCheckInterval = 256;

// Callers hold logMutex, so the cached state below is never raced.
void AppendFileLog(const wchar_t* message) noexcept {
    try {
        static const std::filesystem::path path = LogPath();
        if (path.empty()) return;
        std::error_code error;
        static bool directoryReady = false;
        if (!directoryReady) {
            std::filesystem::create_directories(path.parent_path(), error);
            if (error) return;
            directoryReady = true;
        }
        static unsigned appendsSinceSizeCheck = 0;
        if (appendsSinceSizeCheck++ % kSizeCheckInterval == 0) {
            const auto size = std::filesystem::file_size(path, error);
            if (!error && size >= kMaxLogBytes) {
                auto previous = path;
                previous += L".1";
                std::filesystem::rename(path, previous, error);
            }
        }

        SYSTEMTIME now{};
        GetLocalTime(&now);
        wchar_t timestamp[64]{};
        _snwprintf_s(timestamp, sizeof(timestamp) / sizeof(timestamp[0]), _TRUNCATE,
                     L"%04u-%02u-%02u %02u:%02u:%02u.%03u",
                     static_cast<unsigned>(now.wYear), static_cast<unsigned>(now.wMonth),
                     static_cast<unsigned>(now.wDay), static_cast<unsigned>(now.wHour),
                     static_cast<unsigned>(now.wMinute), static_cast<unsigned>(now.wSecond),
                     static_cast<unsigned>(now.wMilliseconds));
        // A wofstream converts through the "C" locale, which fails on the
        // first non-ASCII character (a Chinese taskbar button or window
        // title) and silently drops the rest of the line. Write UTF-8 bytes.
        const std::wstring line = std::wstring(timestamp) + L" " + message + L"\n";
        const int lineLength = static_cast<int>(line.size());
        const int bytes = WideCharToMultiByte(CP_UTF8, 0, line.data(), lineLength,
                                              nullptr, 0, nullptr, nullptr);
        if (bytes <= 0) return;
        std::string utf8(static_cast<std::size_t>(bytes), '\0');
        WideCharToMultiByte(CP_UTF8, 0, line.data(), lineLength, utf8.data(), bytes,
                            nullptr, nullptr);
        std::ofstream output(path, std::ios::out | std::ios::app);
        if (output) output << utf8;
    } catch (...) {
        // Logging must never become a source of application failure.
    }
}

} // namespace

namespace ledge::native {

void Log(const wchar_t* format, ...) {
    wchar_t message[512]{};
    va_list args;
    va_start(args, format);
    _vsnwprintf_s(message, sizeof(message) / sizeof(message[0]), _TRUNCATE, format, args);
    va_end(args);

    wchar_t output[544]{};
    _snwprintf_s(output, sizeof(output) / sizeof(output[0]), _TRUNCATE,
                 L"[LedgeNative] %ls\n", message);
    OutputDebugStringW(output);
    fwprintf_s(stderr, L"%ls", output);
    static std::mutex logMutex;
    std::lock_guard lock(logMutex);
    AppendFileLog(output);
}

}

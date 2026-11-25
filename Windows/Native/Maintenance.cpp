#include "Maintenance.h"

#include <shellapi.h>

#include <filesystem>
#include <vector>

namespace ledge::native::maintenance {
namespace {

std::wstring NormalizePath(const std::wstring& value) {
    if (value.empty()) return {};
    std::vector<wchar_t> buffer(1024);
    for (;;) {
        const DWORD length = GetFullPathNameW(value.c_str(), static_cast<DWORD>(buffer.size()),
                                              buffer.data(), nullptr);
        if (length == 0) return {};
        if (length < buffer.size()) return std::wstring(buffer.data(), length);
        buffer.resize(static_cast<std::size_t>(length) + 1);
    }
}

bool SamePath(const std::wstring& lhs, const std::wstring& rhs) noexcept {
    const auto left = NormalizePath(lhs);
    const auto right = NormalizePath(rhs);
    return !left.empty() && !right.empty() &&
           CompareStringOrdinal(left.c_str(), -1, right.c_str(), -1, TRUE) == CSTR_EQUAL;
}

} // namespace

CommandLine ParseCommandLine(const wchar_t* commandLine) noexcept {
    CommandLine result;
    int count = 0;
    LPWSTR* arguments = CommandLineToArgvW(commandLine ? commandLine : L"", &count);
    if (!arguments || count == 0) {
        if (arguments) LocalFree(arguments);
        result.valid = false;
        return result;
    }

    // App::Run receives GetCommandLineW(), so argv[0] is the executable path.
    // A maintenance invocation is exactly:
    //   "...\\LedgeNative.exe" --maintenance
    // or the installer-scoped form with one explicit root directory. The
    // helper remains legacy-named; it targets either a legacy LedgeNative.exe
    // resident or the modern Ledge.exe resident in that same installation.
    for (int index = 1; index < count; ++index) {
        const std::wstring argument(arguments[index]);
        if (argument == L"--settings") {
            result.settings = true;
        } else if (argument == L"--background") {
            result.background = true;
        }
    }

    if (count >= 2 && std::wstring(arguments[1]) == L"--maintenance") {
        result.maintenance = true;
        if (count == 2) {
            // no explicit root; the helper's own executable directory is used
        } else if (count == 4 && std::wstring(arguments[2]) == L"--maintenance-root" &&
                   arguments[3][0] != L'\0') {
            result.maintenanceRoot = arguments[3];
        } else {
            result.valid = false;
        }
    } else {
        for (int index = 1; index < count; ++index) {
            if (std::wstring(arguments[index]) == L"--maintenance") result.valid = false;
        }
    }
    LocalFree(arguments);
    return result;
}

std::optional<ProcessIdentity> QueryProcessIdentity(DWORD processId) noexcept {
    if (processId == 0) return std::nullopt;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (!process) return std::nullopt;

    FILETIME creation{}, exit{}, kernel{}, user{};
    DWORD sessionId = 0;
    std::vector<wchar_t> path(1024);
    DWORD pathLength = static_cast<DWORD>(path.size());
    BOOL pathRead = FALSE;
    for (;;) {
        pathLength = static_cast<DWORD>(path.size());
        pathRead = QueryFullProcessImageNameW(process, 0, path.data(), &pathLength);
        if (pathRead || GetLastError() != ERROR_INSUFFICIENT_BUFFER || path.size() >= 32768) break;
        path.resize(path.size() * 2);
    }

    const BOOL timesRead = GetProcessTimes(process, &creation, &exit, &kernel, &user);
    const BOOL sessionRead = ProcessIdToSessionId(processId, &sessionId);
    CloseHandle(process);
    if (!pathRead || !timesRead || !sessionRead || pathLength == 0) return std::nullopt;
    path.resize(pathLength);

    return ProcessIdentity{
        .processId = processId,
        .sessionId = sessionId,
        .creationTime = (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) |
                        static_cast<ULONGLONG>(creation.dwLowDateTime),
        .imagePath = std::wstring(path.begin(), path.end()),
    };
}

bool SameProcess(const ProcessIdentity& expected,
                 const ProcessIdentity& actual) noexcept {
    return expected.processId != 0 && expected.processId == actual.processId &&
           expected.sessionId == actual.sessionId &&
           expected.creationTime == actual.creationTime &&
           SamePath(expected.imagePath, actual.imagePath);
}

Reply ReplyForSummary(const RestoreSummary& summary) noexcept {
    if (summary.status == Status::unknown) return Reply::unknown;
    if (summary.status == Status::unresolved) return Reply::unresolved;
    // Initial maintenance requires cleanup to finish as well. Do not infer
    // current geometry safety merely from a previously set cleanup flag.
    return summary.cleanupPending ? Reply::unresolved : Reply::safe;
}

ExitCode ExitCodeForReply(Reply reply) noexcept {
    switch (reply) {
        case Reply::safe:
            return ExitCode::safe;
        case Reply::unsupported:
            return ExitCode::unsupportedResident;
        case Reply::unresolved:
        case Reply::blocked:
            return ExitCode::unresolved;
        case Reply::invalid:
            return ExitCode::invalidRequest;
        case Reply::unknown:
            return ExitCode::unknown;
    }
    return ExitCode::unknown;
}

bool IsSafeReply(Reply reply) noexcept {
    return reply == Reply::safe;
}

} // namespace ledge::native::maintenance

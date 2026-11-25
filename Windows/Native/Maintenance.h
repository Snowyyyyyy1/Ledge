#pragma once

#include <windows.h>

#include <optional>
#include <string>

namespace ledge::native::maintenance {

enum class Status { safe, unresolved, unknown };

struct RestoreSummary {
    Status status = Status::unknown;
    bool cleanupPending = false;
};

enum class Reply : LRESULT {
    // Every protocol reply is nonzero and tagged. Zero is the normal
    // DefWindowProc/unsupported result and must never authorize maintenance.
    safe = 0x4C440100,
    unresolved = 0x4C440102,
    unknown = 0x4C440103,
    unsupported = 0x4C440104,
    blocked = 0x4C440105,
    invalid = 0x4C440106,
};

enum class ExitCode : int {
    safe = 0,
    invalidRequest = 20,
    unsupportedResident = 21,
    unresolved = 22,
    unknown = 23,
    timeout = 24,
    launcherFailure = 25,
};

struct ProcessIdentity {
    DWORD processId = 0;
    DWORD sessionId = 0;
    ULONGLONG creationTime = 0;
    std::wstring imagePath;
};

struct CommandLine {
    bool maintenance = false;
    bool settings = false;
    bool background = false;
    bool valid = true;
    std::wstring maintenanceRoot;
};

constexpr ULONG_PTR kRequestCopyDataId = 0x4C444D31; // "LDM1"
constexpr wchar_t kRequestPayload[] = L"ledge-maintenance-v1";

CommandLine ParseCommandLine(const wchar_t* commandLine) noexcept;
std::optional<ProcessIdentity> QueryProcessIdentity(DWORD processId) noexcept;
bool SameProcess(const ProcessIdentity& expected,
                 const ProcessIdentity& actual) noexcept;
Reply ReplyForSummary(const RestoreSummary& summary) noexcept;
ExitCode ExitCodeForReply(Reply reply) noexcept;
bool IsSafeReply(Reply reply) noexcept;

} // namespace ledge::native::maintenance

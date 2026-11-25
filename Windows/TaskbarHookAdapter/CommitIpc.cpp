#include "CommitIpc.h"

#include <bcrypt.h>
#include <sddl.h>

#include <algorithm>
#include <cstring>
#include <cwchar>
#include <iterator>
#include <string>
#include <vector>

#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "bcrypt.lib")

namespace ledge::taskbarhook::ipc {
namespace {

constexpr std::uint32_t ClampTimeout(std::uint32_t value) noexcept {
    return std::clamp(value, 1u, 1000u);
}

bool RandomBytes(void* buffer, ULONG size) noexcept {
    return BCryptGenRandom(nullptr, static_cast<PUCHAR>(buffer), size,
                           BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
}

bool AllZero(const std::uint8_t* bytes, std::size_t size) noexcept {
    for (std::size_t index = 0; index < size; ++index) {
        if (bytes[index] != 0) return false;
    }
    return true;
}

bool Io(HANDLE pipe, HANDLE event, HANDLE cancelEvent, const void* buffer, DWORD size,
        bool write, DWORD timeoutMs) noexcept {
    if (pipe == INVALID_HANDLE_VALUE || !event || !buffer || size == 0) return false;
    OVERLAPPED overlapped{};
    overlapped.hEvent = event;
    ResetEvent(event);
    DWORD completed = 0;
    const BOOL immediate = write
        ? WriteFile(pipe, buffer, size, &completed, &overlapped)
        : ReadFile(pipe, const_cast<void*>(buffer), size, &completed, &overlapped);
    if (immediate != FALSE) return completed == size;
    if (GetLastError() != ERROR_IO_PENDING) return false;

    DWORD wait = WAIT_FAILED;
    if (cancelEvent) {
        HANDLE waits[] = {event, cancelEvent};
        wait = WaitForMultipleObjects(2, waits, FALSE, timeoutMs);
    } else {
        wait = WaitForSingleObject(event, timeoutMs);
    }
    if (wait != WAIT_OBJECT_0) {
        // The OVERLAPPED lives on this stack frame. Complete cancellation
        // before returning so the kernel cannot write into reclaimed memory.
        CancelIoEx(pipe, &overlapped);
        (void)GetOverlappedResult(pipe, &overlapped, &completed, TRUE);
        return false;
    }
    if (!GetOverlappedResult(pipe, &overlapped, &completed, FALSE)) return false;
    return completed == size;
}

bool ReadExact(HANDLE pipe, HANDLE event, HANDLE cancelEvent, void* buffer,
               DWORD size, DWORD timeoutMs) noexcept {
    return Io(pipe, event, cancelEvent, buffer, size, false, timeoutMs);
}

bool WriteExact(HANDLE pipe, HANDLE event, HANDLE cancelEvent, const void* buffer,
                DWORD size, DWORD timeoutMs) noexcept {
    return Io(pipe, event, cancelEvent, buffer, size, true, timeoutMs);
}

bool Header(std::uint32_t magic, std::uint16_t version, std::uint16_t type,
            std::uint32_t size, PacketType expected) noexcept {
    return magic == kMagic && version == kVersion &&
           type == static_cast<std::uint16_t>(expected) && size != 0;
}

struct TokenUserBuffer {
    alignas(void*) std::uint8_t bytes[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE]{};
    bool Read(HANDLE process) noexcept {
        HANDLE token = nullptr;
        if (!OpenProcessToken(process, TOKEN_QUERY, &token)) return false;
        DWORD used = 0;
        const bool ok = GetTokenInformation(token, TokenUser, bytes, sizeof(bytes), &used) != FALSE;
        CloseHandle(token);
        return ok;
    }
    PSID Sid() noexcept { return reinterpret_cast<PTOKEN_USER>(bytes)->User.Sid; }
};

bool MakePipeSecurity(SECURITY_ATTRIBUTES& attributes,
                      PSECURITY_DESCRIPTOR& descriptor) noexcept {
    TokenUserBuffer user;
    if (!user.Read(GetCurrentProcess())) return false;
    LPWSTR sid = nullptr;
    if (!ConvertSidToStringSidW(user.Sid(), &sid)) return false;
    // The longest textual Windows SID fits comfortably in this fixed buffer.
    wchar_t sddl[256]{};
    const int count = swprintf_s(sddl, L"D:P(A;;GA;;;%s)", sid);
    LocalFree(sid);
    if (count <= 0 || !ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl, SDDL_REVISION_1, &descriptor, nullptr)) return false;
    attributes = {sizeof(attributes), descriptor, FALSE};
    return true;
}

bool SameUser(HANDLE process) noexcept {
    TokenUserBuffer current, peer;
    return current.Read(GetCurrentProcess()) && peer.Read(process) &&
           EqualSid(current.Sid(), peer.Sid()) != FALSE;
}

bool IsExpectedLedgeServer(HANDLE pipe) noexcept {
    ULONG serverPid = 0;
    if (!GetNamedPipeServerProcessId(pipe, &serverPid) || serverPid == 0) return false;
    HANDLE server = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, serverPid);
    if (!server) return false;

    wchar_t serverPathBuffer[32768]{};
    DWORD serverLength = static_cast<DWORD>(std::size(serverPathBuffer));
    const bool serverPathOk = QueryFullProcessImageNameW(
        server, 0, serverPathBuffer, &serverLength) != FALSE;
    DWORD serverSession = 0, currentSession = 0;
    const bool trusted = serverPathOk && SameUser(server) &&
        ProcessIdToSessionId(serverPid, &serverSession) &&
        ProcessIdToSessionId(GetCurrentProcessId(), &currentSession) &&
        serverSession == currentSession &&
        WaitForSingleObject(server, 0) == WAIT_TIMEOUT;
    CloseHandle(server);
    if (!trusted) return false;

    HMODULE self = nullptr;
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                            reinterpret_cast<LPCWSTR>(&RandomBytes), &self)) {
        return false;
    }
    wchar_t modulePathBuffer[32768]{};
    const DWORD moduleLength = GetModuleFileNameW(
        self, modulePathBuffer, static_cast<DWORD>(std::size(modulePathBuffer)));
    if (moduleLength == 0 || moduleLength >= std::size(modulePathBuffer)) return false;
#ifndef LEDGE_IPC_SELF_TEST
    wchar_t* slash = std::wcsrchr(modulePathBuffer, L'\\');
    if (!slash) return false;
    *(slash + 1) = L'\0';
    if (wcscat_s(modulePathBuffer, L"Ledge.exe") != 0) return false;
#endif
    return CompareStringOrdinal(serverPathBuffer, -1, modulePathBuffer, -1, TRUE) == CSTR_EQUAL;
}

bool IsCanonicalExplorerPath(const wchar_t* image) noexcept {
#ifdef LEDGE_IPC_SELF_TEST
    wchar_t own[32768]{};
    if (!GetModuleFileNameW(nullptr, own, static_cast<DWORD>(std::size(own)))) return false;
    return CompareStringOrdinal(image, -1, own, -1, TRUE) == CSTR_EQUAL;
#else
    wchar_t windowsDirectory[MAX_PATH]{};
    const UINT length = GetWindowsDirectoryW(windowsDirectory,
                                              static_cast<UINT>(std::size(windowsDirectory)));
    if (length == 0 || length >= std::size(windowsDirectory)) return false;
    if (wcscat_s(windowsDirectory, L"\\explorer.exe") != 0) return false;
    return CompareStringOrdinal(image, -1, windowsDirectory, -1, TRUE) == CSTR_EQUAL;
#endif
}

bool PeerIsExplorer(HANDLE pipe, const HelloPacket& hello,
                    DWORD expectedProcessId, std::uint64_t expectedProcessCreated,
                    DWORD expectedSessionId) noexcept {
    if (expectedProcessId == 0 || expectedProcessCreated == 0 || expectedSessionId == 0 ||
        hello.processId != expectedProcessId || hello.processCreated != expectedProcessCreated ||
        hello.sessionId != expectedSessionId) {
        return false;
    }
    ULONG peerPid = 0;
    if (!GetNamedPipeClientProcessId(pipe, &peerPid) || peerPid == 0 ||
        peerPid != hello.processId) return false;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE,
                                 FALSE, peerPid);
    if (!process) return false;
    wchar_t path[32768]{};
    DWORD length = static_cast<DWORD>(std::size(path));
    FILETIME created{}, exit{}, kernel{}, user{};
    const bool times = GetProcessTimes(process, &created, &exit, &kernel, &user) != FALSE;
    const bool live = WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
    const bool pathOk = QueryFullProcessImageNameW(process, 0, path, &length) != FALSE;
    DWORD session = 0;
    const bool sessionOk = ProcessIdToSessionId(peerPid, &session) != FALSE;
    const std::uint64_t createdValue =
        (static_cast<std::uint64_t>(created.dwHighDateTime) << 32) | created.dwLowDateTime;
    DWORD currentSession = 0;
    const bool currentSessionOk =
        ProcessIdToSessionId(GetCurrentProcessId(), &currentSession) != FALSE;
    const bool ok = times && live && pathOk && IsCanonicalExplorerPath(path) &&
                   sessionOk && currentSessionOk && session == hello.sessionId &&
                   currentSession == hello.sessionId && createdValue == hello.processCreated &&
                   SameUser(process);
    CloseHandle(process);
    return ok;
}

bool ExpectedPeerMatches(DWORD processId, std::uint64_t processCreated,
                         DWORD sessionId, DWORD expectedProcessId,
                         std::uint64_t expectedProcessCreated,
                         DWORD expectedSessionId) noexcept {
    return expectedProcessId != 0 && expectedProcessCreated != 0 && expectedSessionId != 0 &&
           processId == expectedProcessId && processCreated == expectedProcessCreated &&
           sessionId == expectedSessionId;
}

bool ValidHello(const HelloPacket& hello) noexcept {
    return Header(hello.magic, hello.version, hello.type, hello.size, PacketType::hello) &&
           hello.size == sizeof(HelloPacket) && hello.processId != 0 &&
           hello.sessionId != 0 && hello.processCreated != 0 &&
           AllZero(hello.reserved, sizeof(hello.reserved));
}

bool ValidRequest(const RequestPacket& request, const HelloPacket& hello,
                  const std::uint8_t challenge[16],
                  std::uint64_t previousSequence) noexcept {
    if (!Header(request.magic, request.version, request.type, request.size,
                PacketType::request) ||
        request.size != sizeof(RequestPacket) ||
        std::memcmp(request.challenge, challenge, 16) != 0 ||
        !AllZero(request.reserved, sizeof(request.reserved)) ||
        request.sequence <= previousSequence || request.tick == 0) {
        return false;
    }
    const auto kind = static_cast<RequestKind>(request.kind);
    if (kind == RequestKind::click) {
        // processId/processCreated identify the target window, not the pipe
        // peer. The peer identity was authenticated during the hello phase.
        return !AllZero(request.claimNonce, sizeof(request.claimNonce)) &&
               request.window != 0 && request.status == 0 &&
               request.processId != 0 && request.processCreated != 0;
    }
    if (kind == RequestKind::installStatus) {
        return AllZero(request.claimNonce, sizeof(request.claimNonce)) &&
               request.window == 0 && request.processId == hello.processId &&
               request.processCreated == hello.processCreated;
    }
    return false;
}

// One fresh kernel mapping per click, named by an unguessable nonce delivered
// only through the authenticated pipe. The timeout and UI action compete for
// the same atomic state. Lost acknowledgements can never replay a claimed click.
struct ClaimMapping final {
    HANDLE handle = nullptr;
    volatile LONG* state = nullptr;
    ~ClaimMapping() noexcept {
        if (state) UnmapViewOfFile(const_cast<LONG*>(state));
        if (handle) CloseHandle(handle);
    }
    bool Open(const std::uint8_t nonce[16], bool create) noexcept {
        wchar_t name[96] = L"Local\\Ledge.TaskbarClaim.";
        constexpr wchar_t hex[] = L"0123456789abcdef";
        const auto offset = std::wcslen(name);
        for (std::size_t i = 0; i < 16; ++i) {
            name[offset + i * 2] = hex[nonce[i] >> 4];
            name[offset + i * 2 + 1] = hex[nonce[i] & 15];
        }
        if (create) {
            SECURITY_ATTRIBUTES attributes{};
            PSECURITY_DESCRIPTOR descriptor = nullptr;
            if (!MakePipeSecurity(attributes, descriptor)) return false;
            handle = CreateFileMappingW(INVALID_HANDLE_VALUE, &attributes,
                                         PAGE_READWRITE, 0, sizeof(LONG), name);
            const DWORD error = GetLastError();
            LocalFree(descriptor);
            if (!handle || error == ERROR_ALREADY_EXISTS) return false;
        } else {
            handle = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, name);
        }
        if (!handle) return false;
        state = static_cast<volatile LONG*>(MapViewOfFile(
            handle, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, sizeof(LONG)));
        return state != nullptr;
    }
};

bool ValidResponse(const ResponsePacket& response, std::uint64_t sequence) noexcept {
    if (!Header(response.magic, response.version, response.type, response.size,
                PacketType::response) ||
        response.size != sizeof(ResponsePacket) || response.sequence != sequence ||
        response.reserved != 0) {
        return false;
    }
    const auto decision = static_cast<DecisionCode>(response.decision);
    const auto reject = static_cast<RejectCode>(response.reject);
    if (decision != DecisionCode::passThrough && decision != DecisionCode::committed) {
        return false;
    }
    if (static_cast<std::uint32_t>(reject) >
        static_cast<std::uint32_t>(RejectCode::internalError)) {
        return false;
    }
    return decision != DecisionCode::committed || reject == RejectCode::none;
}

} // namespace

CommitClient::~CommitClient() noexcept {
    Close();
}

bool CommitClient::Connect(const wchar_t* pipeName, std::uint32_t timeoutMs) noexcept {
    Close();
    if (!pipeName || !*pipeName) return false;
    timeoutMs_ = ClampTimeout(timeoutMs);
    if (!WaitNamedPipeW(pipeName, timeoutMs_)) return false;
    HANDLE pipe = CreateFileW(pipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                              OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nullptr);
    if (pipe == INVALID_HANDLE_VALUE) return false;
    if (!IsExpectedLedgeServer(pipe)) {
        CloseHandle(pipe);
        return false;
    }
    HANDLE event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!event) {
        CloseHandle(pipe);
        return false;
    }
    DWORD mode = PIPE_READMODE_MESSAGE;
    if (!SetNamedPipeHandleState(pipe, &mode, nullptr, nullptr)) {
        CloseHandle(event);
        CloseHandle(pipe);
        return false;
    }
    HelloPacket hello{};
    hello.magic = kMagic;
    hello.version = kVersion;
    hello.type = static_cast<std::uint16_t>(PacketType::hello);
    hello.size = sizeof(hello);
    hello.processId = GetCurrentProcessId();
    DWORD clientSession = 0;
    if (!ProcessIdToSessionId(hello.processId, &clientSession)) {
        CloseHandle(event);
        CloseHandle(pipe);
        return false;
    }
    hello.sessionId = clientSession;
    FILETIME created{}, exit{}, kernel{}, user{};
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exit, &kernel, &user)) {
        CloseHandle(event);
        CloseHandle(pipe);
        return false;
    }
    hello.processCreated =
        (static_cast<std::uint64_t>(created.dwHighDateTime) << 32) | created.dwLowDateTime;
    if (!RandomBytes(hello.clientNonce, sizeof(hello.clientNonce)) ||
        !WriteExact(pipe, event, nullptr, &hello, sizeof(hello), timeoutMs_)) {
        CloseHandle(event);
        CloseHandle(pipe);
        return false;
    }
    ChallengePacket challenge{};
    if (!ReadExact(pipe, event, nullptr, &challenge, sizeof(challenge), timeoutMs_) ||
        !Header(challenge.magic, challenge.version, challenge.type, challenge.size,
                PacketType::challenge) || challenge.size != sizeof(challenge) ||
        !AllZero(challenge.reserved, sizeof(challenge.reserved))) {
        CloseHandle(event);
        CloseHandle(pipe);
        return false;
    }
    pipe_ = pipe;
    event_ = event;
    processId_ = hello.processId;
    processCreated_ = hello.processCreated;
    std::memcpy(challenge_, challenge.challenge, sizeof(challenge_));
    nextSequence_ = 1;
    return true;
}

bool CommitClient::Send(const RequestPacket& request, ResponsePacket& response) noexcept {
    if (!connected() || !event_ || !WriteExact(pipe_, event_, nullptr, &request,
                                                sizeof(request), timeoutMs_) ||
        !ReadExact(pipe_, event_, nullptr, &response, sizeof(response), timeoutMs_) ||
        !ValidResponse(response, request.sequence)) {
        Close();
        return false;
    }
    return true;
}

Decision CommitClient::Commit(const ClickData& click) noexcept {
    if (!connected() || !event_ || click.window == nullptr || click.processId == 0 ||
        click.processCreated == 0 || click.tick == 0) return Decision::passThrough;
    const std::uint64_t sequence = nextSequence_++;
    if (sequence == 0) return Decision::passThrough;
    RequestPacket request{};
    request.magic = kMagic;
    request.version = kVersion;
    request.type = static_cast<std::uint16_t>(PacketType::request);
    request.size = sizeof(request);
    std::memcpy(request.challenge, challenge_, sizeof(challenge_));
    request.sequence = sequence;
    ClaimMapping claim;
    if (!RandomBytes(request.claimNonce, sizeof(request.claimNonce)) ||
        !claim.Open(request.claimNonce, true)) return Decision::passThrough;
    request.window = reinterpret_cast<std::uint64_t>(click.window);
    request.processId = click.processId;
    request.kind = static_cast<std::uint32_t>(RequestKind::click);
    request.processCreated = click.processCreated;
    request.tick = click.tick;
    ResponsePacket response{};
    const bool received = Send(request, response);
    // Cancel before releasing the mapping, including on pipe timeout/disconnect.
    // If Native won the claim, it owns this gesture regardless of the reply.
    const LONG prior = InterlockedCompareExchange(claim.state, 2, 0);
    if (!received) Close();
    return prior == 1 ? Decision::committed : Decision::passThrough;
}

bool CommitClient::ReportInstallStatus(DWORD result) noexcept {
    if (!connected() || !event_ || processId_ == 0 || processCreated_ == 0) return false;
    const std::uint64_t sequence = nextSequence_++;
    if (sequence == 0) return false;
    RequestPacket request{};
    request.magic = kMagic;
    request.version = kVersion;
    request.type = static_cast<std::uint16_t>(PacketType::request);
    request.size = sizeof(request);
    std::memcpy(request.challenge, challenge_, sizeof(challenge_));
    request.sequence = sequence;
    request.processId = processId_;
    request.kind = static_cast<std::uint32_t>(RequestKind::installStatus);
    request.status = result;
    request.processCreated = processCreated_;
    request.tick = GetTickCount64();
    ResponsePacket response{};
    if (!Send(request, response)) return false;
    return response.decision == static_cast<std::uint32_t>(DecisionCode::committed) &&
           response.reject == static_cast<std::uint32_t>(RejectCode::none);
}

void CommitClient::Close() noexcept {
    if (pipe_ != INVALID_HANDLE_VALUE) {
        CancelIoEx(pipe_, nullptr);
        CloseHandle(pipe_);
    }
    if (event_) CloseHandle(event_);
    pipe_ = INVALID_HANDLE_VALUE;
    event_ = nullptr;
    std::memset(challenge_, 0, sizeof(challenge_));
    processId_ = 0;
    processCreated_ = 0;
    nextSequence_ = 1;
}

CommitServer::~CommitServer() noexcept {
    Stop();
}

bool CommitServer::Start(const wchar_t* pipeName, CommitAction action,
                         CommitStatusAction statusAction, void* context) noexcept {
    Stop();
    if (!pipeName || !*pipeName || !action || wcslen(pipeName) >= std::size(pipeName_)) {
        return false;
    }
    wcscpy_s(pipeName_, std::size(pipeName_), pipeName);
    action_ = action;
    statusAction_ = statusAction;
    context_ = context;
    stopEvent_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!stopEvent_) return false;
    thread_ = CreateThread(nullptr, 0, &CommitServer::ThreadEntry, this, 0, nullptr);
    if (!thread_) {
        CloseHandle(stopEvent_);
        stopEvent_ = nullptr;
        action_ = nullptr;
        statusAction_ = nullptr;
        context_ = nullptr;
        return false;
    }
    return true;
}

void CommitServer::SetExpectedPeer(DWORD processId, std::uint64_t processCreated,
                                      DWORD sessionId) noexcept {
    const DWORD previousProcessId = expectedPeerProcessId_.load(std::memory_order_acquire);
    const std::uint64_t previousProcessCreated =
        expectedPeerProcessCreated_.load(std::memory_order_acquire);
    const DWORD previousSessionId = expectedPeerSessionId_.load(std::memory_order_acquire);
    expectedPeerProcessId_.store(processId, std::memory_order_release);
    expectedPeerProcessCreated_.store(processCreated, std::memory_order_release);
    expectedPeerSessionId_.store(sessionId, std::memory_order_release);
    // A connected hook from the previous Explorer instance owns the only pipe
    // instance. Drop it when the expected taskbar identity changes so the next
    // bootstrap can be accepted instead of waiting on a stale idle read.
    if (previousProcessId != 0 &&
        (previousProcessId != processId || previousProcessCreated != processCreated ||
         previousSessionId != sessionId)) {
        const HANDLE activePipe = activePipe_.load(std::memory_order_acquire);
        if (activePipe != INVALID_HANDLE_VALUE) CancelIoEx(activePipe, nullptr);
    }
}

void CommitServer::ClearExpectedPeer() noexcept {
    const DWORD previousProcessId = expectedPeerProcessId_.exchange(0, std::memory_order_acq_rel);
    expectedPeerProcessCreated_.store(0, std::memory_order_release);
    expectedPeerSessionId_.store(0, std::memory_order_release);
    if (previousProcessId != 0) {
        const HANDLE activePipe = activePipe_.load(std::memory_order_acquire);
        if (activePipe != INVALID_HANDLE_VALUE) CancelIoEx(activePipe, nullptr);
    }
}

void CommitServer::Stop() noexcept {
    if (stopEvent_) SetEvent(stopEvent_);
    const HANDLE activePipe = activePipe_.load(std::memory_order_acquire);
    if (activePipe != INVALID_HANDLE_VALUE) CancelIoEx(activePipe, nullptr);
    if (thread_) {
        // The worker may be inside the bounded bridge dispatch. Waiting for
        // its actual exit keeps action_/context_ from racing with the worker
        // and avoids a use-after-free when this object is destroyed.
        WaitForSingleObject(thread_, INFINITE);
        CloseHandle(thread_);
    }
    activePipe_.store(INVALID_HANDLE_VALUE, std::memory_order_release);
    if (stopEvent_) CloseHandle(stopEvent_);
    thread_ = nullptr;
    stopEvent_ = nullptr;
    running_.store(false, std::memory_order_release);
    action_ = nullptr;
    statusAction_ = nullptr;
    context_ = nullptr;
    pipeName_[0] = L'\0';
    ClearExpectedPeer();
}

DWORD WINAPI CommitServer::ThreadEntry(void* context) noexcept {
    auto* server = static_cast<CommitServer*>(context);
    if (!server) return ERROR_INVALID_PARAMETER;
    server->running_.store(true, std::memory_order_release);
    const DWORD result = server->Run();
    server->running_.store(false, std::memory_order_release);
    return result;
}

DWORD CommitServer::Run() noexcept {
    SECURITY_ATTRIBUTES attributes{};
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!MakePipeSecurity(attributes, descriptor)) return ERROR_ACCESS_DENIED;
    DWORD result = ERROR_SUCCESS;
    while (WaitForSingleObject(stopEvent_, 0) != WAIT_OBJECT_0) {
        HANDLE pipe = CreateNamedPipeW(
            pipeName_, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT |
                PIPE_REJECT_REMOTE_CLIENTS,
            1, sizeof(ResponsePacket), sizeof(RequestPacket), kIpcTimeoutMs, &attributes);
        if (pipe == INVALID_HANDLE_VALUE) {
            result = GetLastError();
            break;
        }
        activePipe_.store(pipe, std::memory_order_release);
        HANDLE connectEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (!connectEvent) {
            activePipe_.store(INVALID_HANDLE_VALUE, std::memory_order_release);
            CloseHandle(pipe);
            result = ERROR_NOT_ENOUGH_MEMORY;
            break;
        }
        OVERLAPPED connect{};
        connect.hEvent = connectEvent;
        const BOOL connected = ConnectNamedPipe(pipe, &connect);
        const DWORD connectError = connected ? ERROR_SUCCESS : GetLastError();
        bool accepted = connected != FALSE;
        if (!accepted && connectError == ERROR_IO_PENDING) {
            HANDLE waits[] = {connectEvent, stopEvent_};
            const DWORD wait = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
            if (wait == WAIT_OBJECT_0) {
                DWORD transferred = 0;
                accepted = GetOverlappedResult(pipe, &connect, &transferred, FALSE) != FALSE;
            } else {
                CancelIoEx(pipe, &connect);
                DWORD transferred = 0;
                (void)GetOverlappedResult(pipe, &connect, &transferred, TRUE);
            }
        } else if (!accepted && connectError == ERROR_PIPE_CONNECTED) {
            accepted = true;
        }
        CloseHandle(connectEvent);
        if (accepted && WaitForSingleObject(stopEvent_, 0) != WAIT_OBJECT_0) {
            HANDLE ioEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            if (ioEvent) {
                HelloPacket hello{};
                const DWORD expectedProcessId =
                    expectedPeerProcessId_.load(std::memory_order_acquire);
                const std::uint64_t expectedProcessCreated =
                    expectedPeerProcessCreated_.load(std::memory_order_acquire);
                const DWORD expectedSessionId =
                    expectedPeerSessionId_.load(std::memory_order_acquire);
                if (ReadExact(pipe, ioEvent, stopEvent_, &hello, sizeof(hello), kIpcTimeoutMs) &&
                    ValidHello(hello) &&
                    ExpectedPeerMatches(hello.processId, hello.processCreated, hello.sessionId,
                                        expectedProcessId, expectedProcessCreated,
                                        expectedSessionId) &&
                    PeerIsExplorer(pipe, hello, expectedProcessId, expectedProcessCreated,
                                   expectedSessionId)) {
                    ChallengePacket challenge{};
                    challenge.magic = kMagic;
                    challenge.version = kVersion;
                    challenge.type = static_cast<std::uint16_t>(PacketType::challenge);
                    challenge.size = sizeof(challenge);
                    if (RandomBytes(challenge.challenge, sizeof(challenge.challenge)) &&
                        WriteExact(pipe, ioEvent, stopEvent_, &challenge, sizeof(challenge),
                                   kIpcTimeoutMs)) {
                        std::uint64_t previousSequence = 0;
                        while (WaitForSingleObject(stopEvent_, 0) != WAIT_OBJECT_0) {
                            RequestPacket request{};
                            if (!ReadExact(pipe, ioEvent, stopEvent_, &request,
                                           sizeof(request), INFINITE)) break;
                            if (WaitForSingleObject(stopEvent_, 0) == WAIT_OBJECT_0 ||
                                !ExpectedPeerMatches(
                                    hello.processId, hello.processCreated, hello.sessionId,
                                    expectedPeerProcessId_.load(std::memory_order_acquire),
                                    expectedPeerProcessCreated_.load(std::memory_order_acquire),
                                    expectedPeerSessionId_.load(std::memory_order_acquire))) {
                                break;
                            }
                            ResponsePacket response{};
                            response.magic = kMagic;
                            response.version = kVersion;
                            response.type = static_cast<std::uint16_t>(PacketType::response);
                            response.size = sizeof(response);
                            response.sequence = request.sequence;
                            response.decision = static_cast<std::uint32_t>(DecisionCode::passThrough);
                            response.reject = static_cast<std::uint32_t>(RejectCode::malformed);
                            if (ValidRequest(request, hello, challenge.challenge,
                                              previousSequence)) {
                                previousSequence = request.sequence;
                                const auto kind = static_cast<RequestKind>(request.kind);
                                if (kind == RequestKind::click) {
                                    ClickData click{};
                                    click.window = reinterpret_cast<HWND>(request.window);
                                    click.processId = request.processId;
                                    click.processCreated = request.processCreated;
                                    click.tick = request.tick;
                                    ClaimMapping claim;
                                    Decision decision = Decision::passThrough;
                                    if (claim.Open(request.claimNonce, false)) {
                                        click.claimState = claim.state;
                                        if (InterlockedCompareExchange(claim.state, 0, 0) == 0) {
                                            (void)action_(click, context_);
                                        }
                                        decision = InterlockedCompareExchange(claim.state, 2, 0) == 1
                                            ? Decision::committed : Decision::passThrough;
                                    }
                                    response.decision = static_cast<std::uint32_t>(
                                        decision == Decision::committed ? DecisionCode::committed
                                                                        : DecisionCode::passThrough);
                                    response.reject = static_cast<std::uint32_t>(
                                        decision == Decision::committed ? RejectCode::none
                                                                        : RejectCode::stale);
                                } else if (statusAction_) {
                                    statusAction_(hello.processId, hello.processCreated,
                                                  request.status, context_);
                                    response.decision = static_cast<std::uint32_t>(
                                        DecisionCode::committed);
                                    response.reject = static_cast<std::uint32_t>(RejectCode::none);
                                } else {
                                    response.reject = static_cast<std::uint32_t>(
                                        RejectCode::internalError);
                                }
                            }
                            if (!WriteExact(pipe, ioEvent, stopEvent_, &response,
                                            sizeof(response), kIpcTimeoutMs)) break;
                        }
                    }
                }
                CloseHandle(ioEvent);
            }
        }
        // A timeout closes the Explorer client. Clear the install ACK so the
        // UI timer bootstraps a fresh connection to the still-pinned module.
        if (statusAction_) {
            statusAction_(expectedPeerProcessId_.load(std::memory_order_acquire),
                          expectedPeerProcessCreated_.load(std::memory_order_acquire),
                          ERROR_BROKEN_PIPE, context_);
        }
        DisconnectNamedPipe(pipe);
        activePipe_.store(INVALID_HANDLE_VALUE, std::memory_order_release);
        CloseHandle(pipe);
    }
    LocalFree(descriptor);
    return result;
}

} // namespace ledge::taskbarhook::ipc

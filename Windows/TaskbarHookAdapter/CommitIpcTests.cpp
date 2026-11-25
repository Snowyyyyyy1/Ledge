#include "CommitIpc.h"
#include <cstdio>
#include <cwchar>
#include <string>
using namespace ledge::taskbarhook::ipc;
namespace {
int scenario = 0;
volatile LONG actions = 0;
std::uint64_t Created(HANDLE process) {
    FILETIME a{},b{},c{},d{};
    if (!GetProcessTimes(process,&a,&b,&c,&d)) return 0;
    return (static_cast<std::uint64_t>(a.dwHighDateTime)<<32)|a.dwLowDateTime;
}
Decision Act(const ClickData& click, void*) noexcept {
    if (scenario == 1) return Decision::passThrough;
    if (scenario == 2) Sleep(600); // timeout wins before Native starts
    if (InterlockedCompareExchange(click.claimState,1,0) != 0) return Decision::passThrough;
    InterlockedIncrement(&actions);
    if (scenario == 3) Sleep(600); // Native owns click, response is lost
    return Decision::committed;
}
}
int wmain(int argc, wchar_t** argv) {
    if (argc == 4 && std::wcscmp(argv[1],L"child") == 0) {
        CommitClient client;
        if (!client.Connect(argv[2],250)) return 10;
        ClickData click{};
        click.window=reinterpret_cast<HWND>(1); // never dereferenced by fixture
        click.processId=GetCurrentProcessId();
        click.processCreated=Created(GetCurrentProcess());
        click.tick=GetTickCount64();
        const auto result=client.Commit(click);
        const bool expected=std::wcstol(argv[3],nullptr,10)!=0;
        return (result==Decision::committed)==expected ? 0 : 11;
    }
    wchar_t exe[32768]{};
    GetModuleFileNameW(nullptr,exe,32768);
    for (scenario=0;scenario<4;++scenario) {
        actions=0;
        const std::wstring pipe=L"\\\\.\\pipe\\Ledge.IpcFixture."+std::to_wstring(GetCurrentProcessId())+L"."+std::to_wstring(scenario);
        CommitServer server;
        if (!server.Start(pipe.c_str(),Act,nullptr,nullptr)) return 20;
        if (!WaitNamedPipeW(pipe.c_str(),2000)) {Sleep(100);if(!WaitNamedPipeW(pipe.c_str(),2000))return 21;}
        std::wstring command=L"\""+std::wstring(exe)+L"\" child "+pipe+L" "+((scenario==0||scenario==3)?L"1":L"0");
        STARTUPINFOW startup{};startup.cb=sizeof(startup);
        PROCESS_INFORMATION process{};
        if(!CreateProcessW(exe,command.data(),nullptr,nullptr,FALSE,CREATE_SUSPENDED,nullptr,nullptr,&startup,&process))return 22;
        DWORD session=0;ProcessIdToSessionId(process.dwProcessId,&session);
        server.SetExpectedPeer(process.dwProcessId,Created(process.hProcess),session);
        ResumeThread(process.hThread);CloseHandle(process.hThread);
        const auto wait=WaitForSingleObject(process.hProcess,5000);
        DWORD exit=99;GetExitCodeProcess(process.hProcess,&exit);CloseHandle(process.hProcess);
        server.Stop();
        const LONG expected=(scenario==0||scenario==3)?1:0;
        if(wait!=WAIT_OBJECT_0||exit!=0||actions!=expected) {
            std::printf("FAIL scenario=%d exit=%lu actions=%ld\n",scenario,exit,actions);return 23;
        }
        std::printf("PASS two-process scenario=%d actions=%ld\n",scenario,actions);
    }
    return 0;
}

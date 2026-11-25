#include "HookAdapter.h"
#include "SymbolGate.h"
#include <detours.h>
#include <tlhelp32.h>
#include <atomic>
#include <string>
#include <vector>
namespace {
using namespace ledge::taskbarhook;
using HandleClick = void (WINAPI*)(void*, void*, int, int, int, int);
using GetInt = int (WINAPI*)(void*);
using GetItem = void* (WINAPI*)(void*, int);
using GetWindow = HWND (WINAPI*)(void*);
Addresses addresses{};
Options options{};
HandleClick original{};
std::atomic<bool> installed{}, enabled{};
std::atomic_flag installing = ATOMIC_FLAG_INIT;
thread_local bool inHandler{};
struct Handles {
    std::vector<HANDLE> values;
    ~Handles(){for(HANDLE h:values)CloseHandle(h);}
};
bool readPointer(const void* object, const void*& value) noexcept {
    SIZE_T read{};
    return object && ReadProcessMemory(GetCurrentProcess(),object,&value,sizeof(value),&read)
        && read==sizeof(value);
}
bool modified() noexcept {
    return GetKeyState(VK_SHIFT)<0 || GetKeyState(VK_CONTROL)<0 ||
           GetKeyState(VK_MENU)<0 || GetKeyState(VK_LWIN)<0 || GetKeyState(VK_RWIN)<0;
}
HWND resolve(void* group, int index, int action) noexcept {
    if (action!=0 || index<0 || modified() || inHandler) return nullptr;
    const void* table{};
    if (!readPointer(group,table) || table!=addresses.groupVtable) return nullptr;
    const int type=reinterpret_cast<GetInt>(addresses.getGroupType)(group);
    if (type!=1 && type!=3) return nullptr;
    const int count=reinterpret_cast<GetInt>(addresses.getNumItems)(group);
    if (!eligibleClick(action,type,index,count,false,false)) return nullptr;
    void* item=reinterpret_cast<GetItem>(addresses.getTaskItem)(group,index);
    if (!readPointer(item,table)) return nullptr;
    GetWindow getter{};
    if(table==addresses.windowVtable) getter=reinterpret_cast<GetWindow>(addresses.windowGetWindow);
    else if(table==addresses.immersiveVtable) getter=reinterpret_cast<GetWindow>(addresses.immersiveGetWindow);
    else return nullptr;
    return getter(item);
}
bool capture(HWND window, Click& click) noexcept {
    if(!window || !IsWindow(window))return false;
    DWORD pid{};
    if(!GetWindowThreadProcessId(window,&pid) || !pid)return false;
    HANDLE process=OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION|SYNCHRONIZE,FALSE,pid);
    if(!process)return false;
    FILETIME created{},exit{},kernel{},user{};
    const bool valid=GetProcessTimes(process,&created,&exit,&kernel,&user) &&
                     WaitForSingleObject(process,0)==WAIT_TIMEOUT;
    CloseHandle(process);
    if(!valid)return false;
    DWORD current{};
    if(!IsWindow(window) || !GetWindowThreadProcessId(window,&current) || current!=pid)return false;
    click={window,pid,(static_cast<std::uint64_t>(created.dwHighDateTime)<<32)|created.dwLowDateTime,
           GetTickCount64()};
    return true;
}
void WINAPI intercept(void* self, void* group, int index, int action, int arg4, int arg5) {
    if(enabled.load(std::memory_order_acquire) && !inHandler) {
        // Prevent callbacks from recursively translating another shell action.
        const HWND window=resolve(group,index,action);
        Click click{};
        if(capture(window,click)) {
            inHandler=true;
            const Decision decision=options.handler(click,options.context);
            inHandler=false;
            if(suppressOriginal(decision))return;
        }
    }
    original(self,group,index,action,arg4,arg5);
}
DWORD captureThreads(Handles& handles) {
    HANDLE snapshot=CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD,0);
    if(snapshot==INVALID_HANDLE_VALUE)return GetLastError();
    THREADENTRY32 entry{sizeof(entry)};
    DWORD error=ERROR_SUCCESS;
    if(!Thread32First(snapshot,&entry))error=GetLastError();
    else do {
        if(entry.th32OwnerProcessID!=GetCurrentProcessId() ||
           entry.th32ThreadID==GetCurrentThreadId())continue;
        HANDLE thread=OpenThread(THREAD_SUSPEND_RESUME|THREAD_GET_CONTEXT|THREAD_SET_CONTEXT|
                                THREAD_QUERY_INFORMATION,FALSE,entry.th32ThreadID);
        if(!thread){error=GetLastError();break;}
        try{handles.values.push_back(thread);}catch(...){CloseHandle(thread);error=ERROR_NOT_ENOUGH_MEMORY;break;}
    }while(Thread32Next(snapshot,&entry));
    if(!error && GetLastError()!=ERROR_NO_MORE_FILES)error=GetLastError();
    CloseHandle(snapshot);
    return error;
}
DWORD attach(const Addresses& resolved,const Options& config) {
    if(installed.load())return ERROR_ALREADY_EXISTS;
    Handles threads;
    DWORD error=captureThreads(threads);
    if(error)return error;
    HMODULE pinned{};
    if(!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS|GET_MODULE_HANDLE_EX_FLAG_PIN,
        reinterpret_cast<LPCWSTR>(&intercept),&pinned))return GetLastError();
    HMODULE handlerModule{};
    if(!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS|GET_MODULE_HANDLE_EX_FLAG_PIN,
        reinterpret_cast<LPCWSTR>(config.handler),&handlerModule))return GetLastError();
    addresses=resolved;
    options=config;
    original=reinterpret_cast<HandleClick>(addresses.handleClick);
    LONG result=DetourTransactionBegin();
    if(result!=NO_ERROR)return static_cast<DWORD>(result);
    // Allocate the trampoline before suspending any peer thread that might hold
    // allocator locks. Handles/vector were also gathered before this point.
    result=DetourAttach(reinterpret_cast<PVOID*>(&original),reinterpret_cast<PVOID>(&intercept));
    if(result==NO_ERROR)result=DetourUpdateThread(GetCurrentThread());
    for(HANDLE thread:threads.values) {
        if(result!=NO_ERROR)break;
        result=DetourUpdateThread(thread);
    }
    if(result!=NO_ERROR){DetourTransactionAbort();return static_cast<DWORD>(result);}
    result=DetourTransactionCommit();
    if(result!=NO_ERROR)return static_cast<DWORD>(result);
    installed.store(true,std::memory_order_release);
    enabled.store(true,std::memory_order_release);
    return ERROR_SUCCESS;
}
struct InstallGuard {~InstallGuard(){installing.clear(std::memory_order_release);}};
HWND taskbarWindow() noexcept {
    // Match the loader's target: the taskbar window thread, not an arbitrary
    // Explorer shell-window thread. These can differ on Windows 11.
    HWND taskbar = FindWindowW(L"Shell_TrayWnd", nullptr);
    if (!taskbar) taskbar = FindWindowW(L"Shell_SecondaryTrayWnd", nullptr);
    return taskbar;
}

bool validOptions(const Options* value) noexcept {
    return value && value->bytes==sizeof(Options) && value->abi==1 && value->handler;
}

}
extern "C" DWORD LedgeTaskbarInstall(const ledge::taskbarhook::Options* config) noexcept {
    if(!validOptions(config))return ERROR_INVALID_PARAMETER;
    if(installing.test_and_set(std::memory_order_acquire))return ERROR_BUSY;
    InstallGuard guard;
    if(installed.load())return ERROR_ALREADY_EXISTS;
    // Installation must execute on the existing taskbar UI thread, never DllMain,
    // a remote thread, a worker thread, or a process merely named explorer.exe.
    const HWND taskbar=taskbarWindow();
    if(!taskbar)return ERROR_ACCESS_DENIED;
    DWORD pid{};
    const DWORD thread=GetWindowThreadProcessId(taskbar,&pid);
    if(pid!=GetCurrentProcessId() || thread!=GetCurrentThreadId())return ERROR_ACCESS_DENIED;
    try {
        Addresses resolved;std::string reason;
        ResolveFailure failure = ResolveFailure::runtimeValidation;
        HMODULE module=GetModuleHandleW(L"Taskbar.dll");
        if(!module)return ERROR_INVALID_DATA;
        if(!resolveVerified(module,resolved,reason,&failure))
            return failure == ResolveFailure::revisionMismatch
                ? ERROR_REVISION_MISMATCH : ERROR_INVALID_DATA;
        return attach(resolved,*config);
    }catch(...){return ERROR_NOT_ENOUGH_MEMORY;}
}
extern "C" void LedgeTaskbarDisable() noexcept {enabled.store(false,std::memory_order_release);}
extern "C" BOOL LedgeTaskbarInstalled() noexcept {return installed.load(std::memory_order_acquire)?TRUE:FALSE;}
#ifdef LEDGE_HOOK_SELF_TEST
DWORD InstallFixture(const ledge::taskbarhook::Addresses& resolved,
                     const ledge::taskbarhook::Options& config) noexcept {
    if(!validOptions(&config))return ERROR_INVALID_PARAMETER;
    if(installing.test_and_set(std::memory_order_acquire))return ERROR_BUSY;
    InstallGuard guard;
    try{return attach(resolved,config);}catch(...){return ERROR_NOT_ENOUGH_MEMORY;}
}
#endif

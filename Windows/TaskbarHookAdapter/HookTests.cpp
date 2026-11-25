#include "HookAdapter.h"
#include "Fixture.h"
using namespace fixture_detail;
#include <cstdio>
#include <filesystem>
using namespace ledge::taskbarhook;
namespace {
int groupTag{},windowTag{},immersiveTag{},unknownTag{};
struct Item {const void* table{};HWND window{};};
struct Group {const void* table{&groupTag};int type{1};int count{1};Item* item{};};
int handlerCalls{},getterCalls{},failures{};
Decision decision{Decision::passThrough};
bool recursive{};
Group* activeGroup{};
HWND target{};
int WINAPI getType(void* group){return static_cast<Group*>(group)->type;}
int WINAPI getCount(void* group){return static_cast<Group*>(group)->count;}
void* WINAPI getItem(void* group,int){++getterCalls;return static_cast<Group*>(group)->item;}
HWND WINAPI getWindow(void* item){return static_cast<Item*>(item)->window;}
void call(int action=0,int index=0){fixture(reinterpret_cast<void*>(0x1234),activeGroup,index,action,17,29);}
Decision handler(const Click& click,void* context) noexcept {
    ++handlerCalls;
    if(click.window!=target || click.processId!=GetCurrentProcessId() || !click.processCreated ||
       click.tick>GetTickCount64() || context!=&decision)++failures;
    if(recursive)call();
    return decision;
}
void check(bool ok,const char* name){if(!ok){++failures;std::printf("FAIL: %s\n",name);}}
}
int main() {
    Options config;config.handler=handler;config.context=&decision;
    wchar_t image[32768]{};
    const DWORD length=GetModuleFileNameW(nullptr,image,32768);
    if(!length || length>=32768)return 2;
    const auto dllPath=std::filesystem::path(image).parent_path()/L"LedgeTaskbarHook.dll";
    HMODULE dll=LoadLibraryExW(dllPath.c_str(),nullptr,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32);
    check(dll!=nullptr,"staged production DLL loads");
    if(!dll)return 2;
    const auto installDll=reinterpret_cast<DWORD(*)(const Options*) noexcept>(GetProcAddress(dll,"LedgeTaskbarInstall"));
    const auto installedDll=reinterpret_cast<BOOL(*)() noexcept>(GetProcAddress(dll,"LedgeTaskbarInstalled"));
    const auto disableDll=reinterpret_cast<void(*)() noexcept>(GetProcAddress(dll,"LedgeTaskbarDisable"));
    check(installDll&&installedDll&&disableDll,"production exports");
    if(!installDll||!installedDll||!disableDll){FreeLibrary(dll);return 2;}
    check(!installedDll(),"production initially detached");
    check(installDll(nullptr)==ERROR_INVALID_PARAMETER,"production null options rejected");
    check(installDll(&config)==ERROR_ACCESS_DENIED,"production DLL rejects fixture process");
    disableDll();check(!installedDll(),"production remains detached");
    FreeLibrary(dll);
    check(LedgeTaskbarInstall(nullptr)==ERROR_INVALID_PARAMETER,"null options");
    check(LedgeTaskbarInstall(&config)==ERROR_ACCESS_DENIED,"production refuses non-shell fixture");
    target=CreateWindowExW(0,L"STATIC",L"Ledge self-owned hook fixture",WS_POPUP,0,0,10,10,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr);
    if(!target)return 2;
    Item item{&windowTag,target};Group group;group.item=&item;activeGroup=&group;
    Addresses a{};
    a.handleClick=reinterpret_cast<void*>(&fixture);
    a.getGroupType=reinterpret_cast<void*>(&getType);a.getNumItems=reinterpret_cast<void*>(&getCount);
    a.getTaskItem=reinterpret_cast<void*>(&getItem);a.windowGetWindow=reinterpret_cast<void*>(&getWindow);
    a.immersiveGetWindow=reinterpret_cast<void*>(&getWindow);
    a.groupVtable=&groupTag;a.windowVtable=&windowTag;a.immersiveVtable=&immersiveTag;
    const DWORD result=InstallFixture(a,config);
    check(result==ERROR_SUCCESS,"actual DetourAttach/Commit");
    if(result!=ERROR_SUCCESS){std::printf("attach error=%lu\n",result);DestroyWindow(target);return 1;}
    check(LedgeTaskbarInstalled(),"installed");
    check(InstallFixture(a,config)==ERROR_ALREADY_EXISTS,"duplicate install rejected");
    call();check(originalCalls==1&&handlerCalls==1,"pass-through invokes original exactly once");
    check(seenSelf==reinterpret_cast<void*>(0x1234)&&seenGroup==&group&&seenIndex==0&&seenAction==0&&seen4==17&&seen5==29,"all six ABI arguments preserved");
    decision=Decision::committed;call();check(originalCalls==1&&handlerCalls==2,"committed action suppresses original");
    const int prior=handlerCalls;
    for(int action=1;action<=6;++action)call(action);
    check(handlerCalls==prior&&originalCalls==7,"non-primary actions stay native");
    group.type=3;group.count=2;call();group.count=1;group.type=2;call();group.type=1;
    check(handlerCalls==prior&&originalCalls==9,"multi-window group and launch pins stay native");
    const int getters=getterCalls;call(0,-1);call(0,1);
    check(getterCalls==getters&&originalCalls==11,"invalid indices never call GetTaskItem");
    group.table=&unknownTag;call();group.table=&groupTag;
    item.table=&unknownTag;call();item.table=&windowTag;
    check(handlerCalls==prior&&originalCalls==13,"unknown object classes stay native");
    item.window=nullptr;call();item.window=target;
    check(handlerCalls==prior&&originalCalls==14,"invalid HWND stays native");
    item.table=&immersiveTag;call();item.table=&windowTag;
    check(handlerCalls==prior+1&&originalCalls==14,"immersive item resolved");
    recursive=true;call();recursive=false;
    check(handlerCalls==prior+2&&originalCalls==15,"nested callback cannot double-toggle");
    // Exercise combined groups through the real resolver and trampoline.
    const int groupHandlers=handlerCalls,groupOriginals=originalCalls,groupGetters=getterCalls;
    group.type=3;
    decision=Decision::passThrough;call();
    check(handlerCalls==groupHandlers+1&&originalCalls==groupOriginals+1&&getterCalls==groupGetters+1,
          "single-item combined group resolves but uncommitted action stays native");
    check(seenSelf==reinterpret_cast<void*>(0x1234)&&seenGroup==&group&&seenIndex==0&&seenAction==0&&seen4==17&&seen5==29,
          "combined pass-through preserves all six ABI arguments");
    decision=Decision::committed;call();
    check(handlerCalls==groupHandlers+2&&originalCalls==groupOriginals+1,
          "single-item combined group suppresses only after commit");
    const int blockedHandlers=handlerCalls,blockedGetters=getterCalls,blockedOriginals=originalCalls;
    call(0,-1);call(0,1);
    group.count=0;call();group.count=-1;call();
    // Even a valid index (including zero/last) is not proof of selection.
    // The fixture supplies a managed target: it still must never be queried.
    group.count=2;call(0,0);call(0,1);call(0,2);
    check(handlerCalls==blockedHandlers&&getterCalls==blockedGetters&&originalCalls==blockedOriginals+7,
          "ambiguous combined groups and invalid bounds never query items or invoke handler");
    check(seenGroup==&group&&seenIndex==2&&seenAction==0&&seen4==17&&seen5==29,
          "ambiguous group preserves native arguments");
    group.type=1;group.count=1;
    const int beforeDisable=originalCalls;
    LedgeTaskbarDisable();const int stopped=handlerCalls;call();
    check(handlerCalls==stopped&&originalCalls==beforeDisable+1,"disable is pass-through");
    check(LedgeTaskbarInstalled(),"disable leaves safe pinned trampoline");
    DestroyWindow(target);
    std::printf("Detours fixture: %s; original=%d handler=%d (no Explorer touched)\n",failures?"FAIL":"PASS",originalCalls,handlerCalls);
    return failures?1:0;
}
